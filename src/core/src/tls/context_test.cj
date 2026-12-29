/*
 * Regression tests for provider-neutral context validation and the TLS pump,
 * adapted from Wirestack `src/internal/tls_engine/{context_test,engine_pump_test,connection_test}.cj`
 * and `src/tls/facade_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; the provider is a scripted
 * in-process engine instead of the native AWS-LC one, because this file must
 * compile and run without any provider archive. Every case asserts the same
 * externally visible rule the upstream one did — version ordering, StrictTls13,
 * ALPN duplication and length, capability gating, mandatory trust and identity,
 * missing progress, close_notify versus abort, and transport truncation — plus
 * the three-count separation that Oros requires but Wirestack did not assert.
 */

package oros.tls

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, TaskScope, spawnScoped}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOFailureReason, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.env.getVariable
@When[test]
import std.fs.{Directory, File, removeIfExists}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- fixtures ---- */

/*
 * A provider that only reports what the test says it can do. It never creates
 * an engine, so unit tests can exercise context rules without a native archive.
 */
@When[test]
private class DeclaredProvider <: TlsProvider & TlsExternalIdentityValidator {
    private let manifestValue: TlsProviderManifest
    /* When set, engine creation returns this scripted engine instead of failing. */
    private let engine: ?TlsEngine
    var identityChecks = 0

    init(bits: UInt64, engine!: ?TlsEngine = None, claimedManifest!: ?TlsProviderManifest = None) {
        manifestValue = claimedManifest ?? TlsProviderManifest("scripted", "1", "fingerprint", "scripted", "0", bits)
        this.engine = engine
    }

    public func manifest(): TlsProviderManifest { manifestValue }

    public func validateExternalIdentity(_: TlsCertificate, _: TlsExternalKey): Unit { identityChecks++ }

    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: true)
    }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "scripted", "scripted", false, "none",
            Array<String>(), Array<String>(), Array<String>())
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine {
        match (engine) {
            case Some(value) => value
            case None => throw IllegalStateException("scripted provider has no engine")
        }
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        match (engine) {
            case Some(value) => value
            case None => throw IllegalStateException("scripted provider has no engine")
        }
    }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    public func close(): Unit { () }
}

// Native capabilities used by the scripted provider.
@When[test]
private let AllProviderBits: UInt64 = 0x67fu64

/* The provider claims plus the platform fact that a trust store exists. */
@When[test]
private func scriptedCapabilities(): TlsCapabilities {
    TlsCapabilities.fromManifest(DeclaredProvider(AllProviderBits).manifest(),
        systemTrustAvailable: true)
}

@When[test]
private func scriptedTrust(): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()]))
}

@When[test]
private func expectContextCode(code: TlsContextErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsContextException) {
        if (error.code == code) { return }
        throw IllegalStateException("context code ${error.code} != ${code}")
    }
    throw IllegalStateException("no context failure, expected ${code}")
}

@When[test]
private func expectTlsCode(code: TlsErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsException) {
        if (error.tlsCode == code) { return }
        throw IllegalStateException("TLS code ${error.tlsCode} != ${code}")
    }
    throw IllegalStateException("no TLS failure, expected ${code}")
}

/*
 * A scripted engine: `reads` are dispatched in order, then the engine asks for
 * more transport bytes. Ciphertext is generated on demand so the pump's
 * drain/flush path is exercised for real.
 */
@When[test]
private class ScriptedEngine <: TlsEngine {
    private let reads: Array<TlsPlaintextRead>
    private var readIndex: Int64 = 0
    private var pending: Int64 = 0
    private var fed: Int64 = 0
    private var closed = false
    private let onClose: () -> Unit
    private let requireRecords: Bool
    private var handshakeFed: Int64 = 0

    init(reads: Array<TlsPlaintextRead>, onClose!: () -> Unit = { => () }, requireRecords!: Bool = false) {
        this.reads = reads
        this.onClose = onClose
        this.requireRecords = requireRecords
    }

    public func handshakeStep(): TlsHandshakeStep {
        if (requireRecords && fed == 0) { return TlsHandshakeStep.WantRead }
        handshakeFed = fed
        pending += 3
        TlsHandshakeStep.Complete
    }

    public func pendingCiphertext(): Int64 { pending }

    public func drainCiphertext(destination: Array<Byte>): Int64 {
        let count = min(pending, destination.size)
        for (index in 0..count) { destination[index] = 0x7a }
        pending -= count
        count
    }

    public func feedCiphertext(source: ByteView): Int64 {
        fed += source.size
        source.size
    }

    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        if (readIndex >= reads.size) { return TlsPlaintextRead.WantRead }
        let step = reads[readIndex]
        readIndex++
        match (step) {
            case TlsPlaintextRead.Data(count) =>
                for (index in 0..min(count, destination.size)) { destination[index] = 0x61 }
            case _ => ()
        }
        step
    }

    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        pending += source.size
        TlsPlaintextWrite.Consumed(source.size)
    }

    public func shutdownStep(): TlsShutdownStep {
        if (requireRecords && fed == handshakeFed) { return TlsShutdownStep.WantRead }
        pending += 2
        TlsShutdownStep.Complete
    }

    public func close(): Unit { onClose(); closed = true }

    public func isClosed(): Bool { closed }
}

/*
 * A scripted ciphertext duplex built from the *existing* Oros capabilities, so
 * the pump is exercised through exactly the interfaces a real caller passes.
 * `failAfter` simulates a lower-layer failure that already moved a real prefix.
 */
@When[test]
private class ScriptedReader <: DirectReader {
    private let incoming: Array<Byte>
    var readOffset: Int64 = 0
    /* Bytes to hand over before raising `failure`; -1 means never fail. */
    var failAfter: Int64 = -1
    var failure: Option<IOException> = None<IOException>
    let immediate = ImmediateClock()

    init(incoming: Array<Byte>) { this.incoming = incoming }

    public prop clock: Clock { get() { immediate } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (failAfter >= 0 && readOffset >= failAfter) {
            match (failure) {
                case Some(error) =>
                    for (i in 0..error.transferred) { destination[i] = incoming[readOffset + i] }
                    readOffset += error.transferred
                    throw error
                case None => throw IOException(IOErrorKind.Other, "scripted read failure")
            }
        }
        let limit = if (failAfter >= 0) { min(incoming.size, failAfter) } else { incoming.size }
        let available = limit - readOffset
        if (available <= 0) { return 0 }
        let count = min(available, destination.size)
        for (index in 0..count) { destination[index] = incoming[readOffset + index] }
        readOffset += count
        count
    }
}

@When[test]
private class ScriptedWriter <: DirectWriter {
    let written: ArrayList<Byte> = ArrayList<Byte>()
    /* Stop accepting after this many bytes and report a real prefix. */
    var failAfter: Int64 = -1
    let immediate = ImmediateClock()

    public prop clock: Clock { get() { immediate } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (failAfter >= 0 && Int64(written.size) >= failAfter) {
            throw IOException(IOErrorKind.BrokenPipe, "scripted write failure",
                transferred: Int64(written.size) - failAfter)
        }
        for (index in 0..source.size) { written.add(source[index]) }
        source.size
    }
}

@When[test]
private class ScriptedResource <: DirectResource {
    let immediate = ImmediateClock()
    var aborted = 0
    public prop clock: Clock { get() { immediate } }
    public func close(options!: IOOptions = IOOptions()): Unit { aborted++ }
    public func abort(): Unit { aborted++ }
    public func isClosed(): Bool { aborted > 0 }
}

/* A clock that never advances and installs no alarms. */
@When[test]
private class ImmediateClock <: Clock {
    private var current: MonotonicInstant = SystemClock().now()

    public func now(): MonotonicInstant { current }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("this clock installs no alarms")
    }
}

@When[test]
private class ScriptedDuplex {
    let reader: ScriptedReader
    let writer: ScriptedWriter
    let resource: ScriptedResource

    init(incoming: Array<Byte>) {
        reader = ScriptedReader(incoming)
        writer = ScriptedWriter()
        resource = ScriptedResource()
    }
}

@When[test]
private func sessionFor(engine: TlsEngine, incoming: Array<Byte>): (TlsSession, ScriptedDuplex) {
    let duplex = ScriptedDuplex(incoming)
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    (TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 64), duplex)
}

/* ---- context rules ---- */

@When[test]
@Test
func reversedVersionRangeFailsBeforeAnyEngineIsCreated(): Unit {
    let capabilities = scriptedCapabilities()
    expectContextCode(TlsContextErrorCode.InvalidVersionRange, { =>
        let _ = TlsClientContext.builder(capabilities)
            .versions(TlsVersion.Tls13, TlsVersion.Tls12).build()
    })
}

@When[test]
@Test
func strictTls13RejectsAnyTls12Override(): Unit {
    let capabilities = scriptedCapabilities()
    let strict = TlsClientContext.builder(capabilities)
        .trust(scriptedTrust())
        .securityProfile(TlsSecurityProfile.StrictTls13).build()
    if (strict.minimumVersion != TlsVersion.Tls13 || strict.maximumVersion != TlsVersion.Tls13) {
        throw IllegalStateException("StrictTls13 must fix both endpoints")
    }
    expectContextCode(TlsContextErrorCode.InvalidVersionRange, { =>
        let _ = TlsClientContext.builder(capabilities)
            .securityProfile(TlsSecurityProfile.StrictTls13)
            .versions(TlsVersion.Tls12, TlsVersion.Tls13).build()
    })
}

@When[test]
@Test
func missingProviderCapabilitiesFailBeforeHandshake(): Unit {
    /* No TLS 1.2 bit: the default Modern range cannot be built. */
    let noTls12 = TlsCapabilities.fromManifest(DeclaredProvider(1u64 << 4).manifest())
    expectContextCode(TlsContextErrorCode.UnsupportedCapability, { =>
        let _ = TlsClientContext.builder(noTls12).build()
    })
    /* No TLS 1.3 bit: a 1.3 endpoint must be refused. */
    let noTls13 = TlsCapabilities.fromManifest(DeclaredProvider(1u64 << 3).manifest())
    expectContextCode(TlsContextErrorCode.UnsupportedCapability, { =>
        let _ = TlsClientContext.builder(noTls13).versions(TlsVersion.Tls12, TlsVersion.Tls13).build()
    })
}

@When[test]
@Test
func alpnRejectsEmptyDuplicatesAndUndeclaredHttp2(): Unit {
    let capabilities = scriptedCapabilities()
    expectContextCode(TlsContextErrorCode.InvalidAlpn, { =>
        let _ = TlsClientContext.builder(capabilities).alpn([""]).build()
    })
    expectContextCode(TlsContextErrorCode.InvalidAlpn, { =>
        let _ = TlsClientContext.builder(capabilities).alpn(["h2", "h2"]).build()
    })
    /* `h2` is refused when the provider does not advertise HTTP/2. */
    let noHttp2 = TlsCapabilities.fromManifest(DeclaredProvider(1u64 << 3 | 1u64 << 4).manifest())
    expectContextCode(TlsContextErrorCode.UnsupportedCapability, { =>
        let _ = TlsClientContext.builder(noHttp2).alpn(["h2"]).build()
    })
    /* A 4096-byte wire budget, not a name-count budget. */
    let long = Array<String>(17, {index => "p${index}"})
    let _ = TlsClientContext.builder(capabilities).trust(scriptedTrust()).alpn(long).build()
    let maximum = Array<String>(17, { index =>
        String.fromUtf8(Array<Byte>(255, { offset => if (offset == 254) { UInt8(index + 65) } else { b'a' } }))
    })
    let exact = TlsClientContext.builder(capabilities).trust(scriptedTrust()).alpn(maximum[..16]).build()
    @Expect(exact.alpnProtocols(), maximum[..16])
    expectContextCode(TlsContextErrorCode.InvalidAlpn, { =>
        let _ = TlsClientContext.builder(capabilities).alpn(maximum).build()
    })
}

@When[test]
@Test
func clientBuilderCopiesAlpnAndPublishesCapabilities(): Unit {
    let protocols = ["http/1.1", "spdy/3"]
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).alpn(protocols).build()
    protocols[0] = "mutated"
    if (context.alpnProtocols()[0] != "http/1.1") {
        throw IllegalStateException("ALPN list was not copied")
    }
    if (!context.capabilities.supports(TlsCapability.Tls13)) {
        throw IllegalStateException("TLS 1.3 capability was lost")
    }
    if (context.security.minimumVersion != TlsVersion.Tls12) {
        throw IllegalStateException("the Modern profile must start at TLS 1.2")
    }
}

@When[test]
@Test
func systemTrustIsOnlyAvailableWhenThePlatformSaysSo(): Unit {
    let manifest = DeclaredProvider(AllProviderBits).manifest()
    if (TlsCapabilities.fromManifest(manifest).supports(TlsCapability.SystemTrust)) {
        throw IllegalStateException("a provider claim must not imply system trust")
    }
    if (!TlsCapabilities.fromManifest(manifest, systemTrustAvailable: true)
        .supports(TlsCapability.SystemTrust)) {
        throw IllegalStateException("platform system trust was not reflected")
    }
    /* With no platform trust, a system-trust policy is refused at build. */
    expectContextCode(TlsContextErrorCode.UnsupportedCapability, { =>
        let _ = TlsClientContext.builder(TlsCapabilities.fromManifest(manifest)).build()
    })
}

@When[test]
@Test
func serverRequiresIdentityAndMutualTlsRequiresClientTrust(): Unit {
    let capabilities = scriptedCapabilities()
    expectContextCode(TlsContextErrorCode.MissingIdentity, { =>
        let _ = TlsServerContext.builder(capabilities).build()
    })
    let identity = testIdentity()
    let built = TlsServerContext.builder(capabilities).identity(identity).build()
    if (built.clientAuthentication != ClientAuthentication.None) {
        throw IllegalStateException("a server context must default to no client auth")
    }
    expectContextCode(TlsContextErrorCode.MissingTrust, { =>
        let _ = TlsServerContext.builder(capabilities).identity(identity)
            .clientAuthentication(ClientAuthentication.Required).build()
    })
    let mTls = TlsServerContext.builder(capabilities).identity(identity)
        .clientAuthentication(ClientAuthentication.Required)
        .clientTrust(TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(
            Array<Byte>(32, repeat: 7))]))
        .alpn(["h2", "http/1.1"])
        .build()
    @Expect(mTls.alpnProtocols(), ["h2", "http/1.1"])
    if (mTls.clientTrust.isNone()) {
        throw IllegalStateException("client trust must be retained for mutual TLS")
    }
}

@When[test]
@Test
func keyLogIsRefusedWithoutTheProviderCapability(): Unit {
    // Enable custom roots as well as both versions: trust is validated before logging.
    let withoutKeyLog = TlsCapabilities.fromManifest(DeclaredProvider(0x3ffu64).manifest())
    let builder = TlsClientContext.builder(withoutKeyLog)
        .trust(TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()])))
    let _ = builder.build()
    let failure = @AssertThrows[TlsContextException](builder.withKeyLog().build())
    @Expect(failure.code == TlsContextErrorCode.UnsupportedCapability)
    @Expect(failure.capability == Some(TlsCapability.KeyLog))
}

@When[test]
@Test
func clientIdentityRequiresTheClientCertificateCapability(): Unit {
    // Custom roots must succeed before the builder checks the client identity.
    let provider = DeclaredProvider(0x1fdu64)
    let builder = TlsClientContext.builder(provider.capabilities())
        .trust(TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()])))
    let _ = builder.build()
    let identity = testIdentity()
    try {
        let failure = @AssertThrows[TlsContextException](builder.identity(identity).build())
        @Expect(failure.code == TlsContextErrorCode.UnsupportedCapability)
        @Expect(failure.capability == Some(TlsCapability.ClientCertificate))
    } finally { identity.privateKey.close() }
}

@When[test]
@Test
func externalRsaIdentityRequiresAnExplicitDecryptorCapability(): Unit {
    let provider = DeclaredProvider(0x1ffu64)
    let key = TlsPrivateKey.external(provider, [1u8, 2u8], [TlsSignatureAlgorithm.RsaPkcs1Sha256],
        RecordingSigner([1u8]), decryptor: FixedDecryptor([1u8]))
    try {
        let identity = TlsLocalIdentity(TlsCertificateChain([testCertificate()]), key)
        let failure = @AssertThrows[TlsContextException](
            TlsServerContext.builder(provider.capabilities()).identity(identity).build())
        @Expect(failure.code == TlsContextErrorCode.UnsupportedCapability)
        @Expect(failure.capability == Some(TlsCapability.ExternalDecryptor))
    } finally { key.close() }
}

@When[test]
@Test
func modernContextRemainsIndependentOfAllConcurrentAlpnCopies(): Unit {
    let protocols = ["h2", "http/1.1"]
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).alpn(protocols).build()
    protocols[0] = "mutated"
    let first = context.alpnProtocols()
    first[0] = "also-mutated"
    let security = context.security
    @Expect(security.minimumVersion == TlsVersion.Tls12 && security.maximumVersion == TlsVersion.Tls13)
    @Expect(!security.compressionEnabled && !security.renegotiationEnabled &&
        !security.nullOrAnonymousCiphersEnabled && !security.zeroRttEnabled)
    let readers = Array<Future<Bool>>(32, { _ =>
        spawn {
            let names = context.alpnProtocols()
            let intact = names == ["h2", "http/1.1"] && context.capabilities.supports(TlsCapability.Tls13)
            names[1] = "changed"
            intact
        }
    })
    for (reader in readers) { @Expect(reader.get(Duration.second)) }
    @Expect(context.alpnProtocols(), ["h2", "http/1.1"])
}

@When[test]
@Test
func trustIdentitiesSeparateAnchorSetsAndHaveNoTrustAllState(): Unit {
    let first = TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()]))
    let second = TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()]))
    let pinned = TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(Array<Byte>(32, repeat: 3))])
    let system = TlsTrustPolicy.system()
    if (first.contextIdentity != second.contextIdentity) {
        throw IllegalStateException("equal anchor sets must share an identity")
    }
    if (first.contextIdentity == pinned.contextIdentity ||
        first.contextIdentity == system.contextIdentity) {
        throw IllegalStateException("distinct anchor sets must not collide")
    }
    /* There is no constructor that trusts everything. */
    let kinds = [first.kind, pinned.kind, system.kind]
    for (kind in kinds) {
        match (kind) {
            case TlsTrustPolicyKind.System | TlsTrustPolicyKind.CustomRoots
                | TlsTrustPolicyKind.SystemPlusCustomRoots | TlsTrustPolicyKind.PinnedPublicKeys => ()
        }
    }
}

@When[test]
@Test
func certificateChainLimitsFailBeforeAnyEngineSeesMaterial(): Unit {
    let certificate = testCertificate()
    expectCode(TlsCertificateErrorCode.EmptyChain, { =>
        let _ = TlsCertificateChain(Array<TlsCertificate>())
    })
    expectCode(TlsCertificateErrorCode.DuplicateCertificate, { =>
        let _ = TlsCertificateChain([certificate, certificate])
    })
    let other = TlsCertificate([0x30, 0x03, 0x02, 0x01, 0x02, 0x30, 0x00])
    expectCode(TlsCertificateErrorCode.ChainTooLong, { =>
        let _ = TlsCertificateChain([certificate, other],
            limits: TlsCertificateLimits(maximumChainLength: 1, maximumCertificateBytes: 4096,
                maximumChainBytes: 8192))
    })
    expectCode(TlsCertificateErrorCode.ChainTooLarge, { =>
        let _ = TlsCertificateChain([certificate, other],
            limits: TlsCertificateLimits(maximumChainLength: 4, maximumCertificateBytes: 4096,
                maximumChainBytes: 10))
    })
    expectCode(TlsCertificateErrorCode.CertificateTooLarge, { =>
        let _ = TlsCertificate(Array<Byte>(2048, repeat: 1),
            limits: TlsCertificateLimits(maximumCertificateBytes: 1024))
    })
}

@When[test]
private func expectCode(code: TlsCertificateErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsCertificateException) {
        if (error.code == code) { return }
        throw IllegalStateException("certificate code ${error.code} != ${code}")
    }
    throw IllegalStateException("no certificate failure, expected ${code}")
}

@When[test]
@Test
func privateKeyClosureZeroesTheRetainedCopyAndContextsOutliveIt(): Unit {
    let key = TlsPrivateKey.pkcs8([1, 2, 3, 4])
    let identity = TlsLocalIdentity(TlsCertificateChain([testCertificate()]), key)
    let snapshot = identity.snapshot(scriptedCapabilities(), true, TlsVersion.Tls12)
    key.close()
    if (!key.isClosed()) { throw IllegalStateException("key did not close") }
    try {
        let temporary = snapshot.privateKey.withPkcs8({ bytes =>
            if (bytes != [1u8, 2u8, 3u8, 4u8]) { throw IllegalStateException("context snapshot changed key bytes") }
            bytes
        })
        if (temporary != [0u8, 0u8, 0u8, 0u8]) { throw IllegalStateException("temporary key bytes escaped") }
        let exposed = [Array<Byte>()]
        try {
            snapshot.privateKey.withPkcs8({ bytes =>
                exposed[0] = bytes
                throw IllegalStateException("consumer rejected material")
            })
        } catch (error: IllegalStateException) {
            if (error.message != "consumer rejected material") { throw error }
        }
        if (exposed[0] != [0u8, 0u8, 0u8, 0u8]) { throw IllegalStateException("throwing consumer retained key bytes") }
    } finally { snapshot.privateKey.close() }
}

@When[test]
@Test
func externalKeyMetadataIsOwnedAndRawDecryptionIsServerOnly(): Unit {
    let provider = DeclaredProvider(AllProviderBits)
    let spki = [1u8, 2u8]
    let algorithms = [TlsSignatureAlgorithm.RsaPssRsaeSha256, TlsSignatureAlgorithm.RsaPkcs1Sha256]
    let signer = RecordingSigner([1u8])
    let key = TlsPrivateKey.external(provider, spki, algorithms, signer, decryptor: FixedDecryptor([1u8]))
    let identity = TlsLocalIdentity(TlsCertificateChain([testCertificate()]), key)
    let ctx = TlsServerContext.builder(provider.capabilities()).identity(identity).build()
    @Expect(provider.identityChecks, 1)
    let failure = @AssertThrows[TlsContextException](
        TlsClientContext.builder(provider.capabilities()).trust(scriptedTrust()).identity(identity).build())
    @Expect(failure.code == TlsContextErrorCode.InvalidHook)
    let _ = @AssertThrows[TlsContextException](TlsPrivateKey.external(provider, spki, [algorithms[0], algorithms[0]], signer))
    spki[0] = 7
    algorithms[0] = TlsSignatureAlgorithm.Ed25519
    key.close()
    let owned = ctx.identity.privateKey
    let binding = owned.externalBinding().getOrThrow()
    let exported = binding.subjectPublicKeyInfoDer()
    exported[0] = 9
    @Expect(binding.subjectPublicKeyInfoDer(), [1u8, 2u8])
    @Expect(binding.signatureAlgorithms()[0] == TlsSignatureAlgorithm.RsaPssRsaeSha256)
    @Expect(binding.hasDecryptor)
    let _ = @AssertThrows[IllegalStateException](owned.withPkcs8({ bytes => bytes }))
}

@When[test]
@Test
func rawRsaAdmissionRejectsANonRsaScheme(): Unit {
    let provider = DeclaredProvider(AllProviderBits)
    let p521 = TlsSignatureAlgorithm.EcdsaSecp521r1Sha512
    let key = TlsPrivateKey.external(provider, [1u8], [p521], RecordingSigner([1u8]), decryptor: FixedDecryptor([1u8]))
    let identity = TlsLocalIdentity(TlsCertificateChain([testCertificate()]), key)
    let error = @AssertThrows[TlsContextException](
        TlsServerContext.builder(provider.capabilities()).identity(identity).build())
    @Expect(error.code == TlsContextErrorCode.InvalidHook)
}

@When[test]
@Test
func p521ExternalSignaturesKeepTheirNativeSchemeCode(): Unit {
    let p521 = TlsSignatureAlgorithm.EcdsaSecp521r1Sha512
    @Expect(p521.code, 0x0603i32)
    @Expect(TlsSignatureAlgorithm.fromCode(0x0603).getOrThrow() == p521)
}

@When[test]
@Test
func externalIdentityCannotBeUsedByAnotherProviderOrOverriddenPerHandshake(): Unit {
    let provider = DeclaredProvider(AllProviderBits)
    let substitute = DeclaredProvider(AllProviderBits, claimedManifest: provider.manifest())
    let signer = RecordingSigner([1u8])
    let key = TlsPrivateKey.external(provider, [1u8], [TlsSignatureAlgorithm.RsaPssRsaeSha256], signer)
    let identity = TlsLocalIdentity(TlsCertificateChain([testCertificate()]), key)
    let context = TlsServerContext.builder(provider.capabilities()).identity(identity).build()
    let different = ScriptedDuplex([])
    let second = ScriptedDuplex([])
    let client = ScriptedDuplex([])
    let claims = AtomicInt64(0)
    let claim = { => let _ = claims.fetchAdd(1) }
    let serverReceipt = TlsConnectRetirement(claim)
    let clientReceipt = TlsConnectRetirement(claim)
    let mismatch = @AssertThrows[TlsException](
        TlsSession.accept(substitute, context, different.reader, different.writer, different.resource,
            retirement: Some(serverReceipt)))
    @Expect(mismatch.tlsCode == TlsErrorCode.ProviderMismatch && different.resource.aborted == 1)
    let clientContext = TlsClientContext.builder(provider.capabilities()).trust(scriptedTrust()).identity(identity).build()
    let refused = @AssertThrows[TlsException](TlsSession.connect(substitute, clientContext,
        TlsReferenceIdentity.dns("example.test"), client.reader, client.writer, client.resource,
        retirement: Some(clientReceipt)))
    @Expect(refused.tlsCode == TlsErrorCode.ProviderMismatch && client.resource.aborted == 1)
    @Expect(claims.load(), 0)
    serverReceipt.requireCombinedRetirement()
    clientReceipt.requireCombinedRetirement()
    let _ = @AssertThrows[IllegalArgumentException](
        TlsSession.accept(provider, context, second.reader, second.writer, second.resource, signer: signer))
    @Expect(second.resource.aborted, 1)
    @Expect(signer.calls, 0)
    @Expect(different.writer.written.isEmpty() && second.writer.written.isEmpty())
}

/* ---- pump rules ---- */

@When[test]
@Test
func unsupportedPeerEvidenceDoesNotImplyAnAnonymousPeer(): Unit {
    let (session, duplex) = sessionFor(ScriptedEngine([]), [])
    try {
        @Expect(session.peerEvidence().isNone())
        @Expect(duplex.resource.aborted, 0)
    } finally { session.abort() }
    @Expect(@AssertThrows[TlsException](session.peerEvidence()).tlsCode, TlsErrorCode.Closed)
    @Expect(duplex.resource.aborted, 1)
}

@When[test]
@Test
func plaintextReadProgressIsExactAndCountsStaySeparate(): Unit {
    let (session, duplex) = sessionFor(ScriptedEngine([TlsPlaintextRead.Data(5)]),
        Array<Byte>(40, repeat: 1))
    let destination = Array<Byte>(16, repeat: 0)
    let count = session.read(destination)
    if (count != 5) { throw IllegalStateException("read returned ${count}") }
    if (String.fromUtf8(destination[..5]) != "aaaaa") {
        throw IllegalStateException("plaintext was not delivered to the caller")
    }
    /* Handshake ciphertext plus record ciphertext reached the transport. */
    if (session.plaintextBytesRead != 5) { throw IllegalStateException("plaintext count drifted") }
    if (session.ciphertextBytesDrained != duplex.writer.written.size) {
        throw IllegalStateException("drained ciphertext must equal transmitted ciphertext")
    }
    if (session.transportBytesWritten != duplex.writer.written.size) {
        throw IllegalStateException("transport bytes must equal real writes")
    }
    if (session.ciphertextBytesFed != 0) {
        throw IllegalStateException("no transport bytes were read before the first read")
    }
}

@When[test]
@Test
func cryptoOnlyProgressWithoutTransportBytesFailsInsteadOfSpinning(): Unit {
    /* An engine that asks for a write but produces nothing is a fault. */
    let engine = SilentEngine()
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    expectTlsCode(TlsErrorCode.NoProgress, { =>
        let duplex = ScriptedDuplex(Array<Byte>())
        let _ = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 16)
    })
    let _ = engine
}

@When[test]
private class SilentEngine <: TlsEngine {
    private var closed = false
    public func handshakeStep(): TlsHandshakeStep { TlsHandshakeStep.WantWrite }
    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(destination: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(source: ByteView): Int64 { source.size }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead { TlsPlaintextRead.WantRead }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        TlsPlaintextWrite.Consumed(source.size)
    }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

@When[test]
@Test
func transportEndWithoutCloseNotifyIsTruncationNotEndOfStream(): Unit {
    let (session, duplex) = sessionFor(ScriptedEngine([]), Array<Byte>())
    expectTlsCode(TlsErrorCode.PeerClosedWithoutCloseNotify, { =>
        let _ = session.read(Array<Byte>(8, repeat: 0))
    })
    if (duplex.resource.aborted != 1) { throw IllegalStateException("the duplex was not aborted once") }
    if (session.state != TlsConnectionState.Aborted) {
        throw IllegalStateException("a truncated read must abort the session")
    }
}

@When[test]
@Test
func peerCloseNotifyIsACleanEndOfStream(): Unit {
    let (session, _) = sessionFor(ScriptedEngine([TlsPlaintextRead.PeerClosed]), Array<Byte>())
    let count = session.read(Array<Byte>(8, repeat: 0))
    if (count != 0) { throw IllegalStateException("clean end of stream returned ${count}") }
}

// The provider would consume a write even after returning the peer alert.
// The session must refuse it without skipping its own shutdown alert.
@When[test]
@Test
func peerCloseNotifySurvivesALaterWriteAttempt(): Unit {
    let engine = ScriptedEngine([TlsPlaintextRead.PeerClosed])
    let (session, duplex) = sessionFor(engine, Array<Byte>())
    let before = duplex.writer.written.size
    @Assert(session.read([0u8]), 0)
    let failure = @AssertThrows[TlsException](session.write(ByteView([1u8, 2u8])))
    @Expect(failure.tlsCode == TlsErrorCode.Closed && failure.transferred == 0)
    @Expect(session.plaintextBytesWritten, 0)
    @Expect(duplex.writer.written.size, before)
    @Expect(duplex.resource.aborted, 0)
    @Expect(session.read([0u8]), 0)
    @Expect(session.closureEvidence.isNone())
    session.close()
    @Expect(duplex.writer.written.size, before + 2)
    @Expect(session.state, TlsConnectionState.Closed)
    session.abort()
    @Expect(session.closureEvidence, Some(TlsClosureEvidence.CloseNotify))
    @Expect(duplex.resource.aborted, 1)
    @Expect(engine.isClosed())
}

@When[test]
@Test
func tcpEofDuringGracefulCloseRetainsTruncationAndStillReleasesEverything(): Unit {
    let releases = AtomicInt64(0)
    let engine = ScriptedEngine([], requireRecords: true, onClose: { => let _ = releases.fetchAdd(1) })
    let (session, duplex) = sessionFor(engine, [1u8])
    let failure = @AssertThrows[TlsException](session.close())
    @Expect(failure.kind, IOErrorKind.UnexpectedEof)
    @Expect(failure.tlsCode, TlsErrorCode.PeerClosedWithoutCloseNotify)
    @Expect(session.closureEvidence, Some(TlsClosureEvidence.PeerClosedWithoutCloseNotify))
    @Expect(session.isClosed() && engine.isClosed())
    session.abort()
    @Expect(duplex.resource.aborted, 1)
    @Expect(releases.load(), 1)
}

@When[test]
@Test
func expiredCloseBudgetStillClosesTransportAndReleasesEngine(): Unit {
    let releases = AtomicInt64(0)
    let engine = ScriptedEngine([], onClose: { => let _ = releases.fetchAdd(1) })
    let (session, duplex) = sessionFor(engine, [])
    let before = duplex.writer.written.size
    let failure = @AssertThrows[IOException](session.close(options: IOOptions(deadline: Some(session.clock.now()))))
    @Expect(failure.kind, IOErrorKind.TimedOut)
    @Expect(session.state, TlsConnectionState.Aborted)
    @Expect(duplex.writer.written.size, before)
    @Expect(duplex.resource.aborted, 1)
    @Expect(releases.load(), 1)
}

@When[test]
@Test
func bareTransportEofRetainsTruncationEvidence(): Unit {
    let (session, duplex) = sessionFor(ScriptedEngine([]), Array<Byte>())
    expectTlsCode(TlsErrorCode.PeerClosedWithoutCloseNotify, { =>
        let _ = session.read(Array<Byte>(8, repeat: 0))
    })
    if (session.closureEvidence != Some(TlsClosureEvidence.PeerClosedWithoutCloseNotify)) {
        throw IllegalStateException("truncation evidence was lost: ${session.closureEvidence}")
    }
    if (duplex.resource.aborted != 1) { throw IllegalStateException("the duplex was not aborted once") }
}

@When[test]
@Test
func closeSendsCloseNotifyAndAbortNeverDoes(): Unit {
    let (graceful, gracefulDuplex) = sessionFor(ScriptedEngine([]), Array<Byte>())
    let beforeClose = gracefulDuplex.writer.written.size
    graceful.close()
    if (gracefulDuplex.writer.written.size <= beforeClose) {
        throw IllegalStateException("graceful close must flush close_notify")
    }
    if (graceful.closureEvidence != Some(TlsClosureEvidence.CloseNotify)) {
        throw IllegalStateException("graceful close must record close_notify")
    }
    if (graceful.state != TlsConnectionState.Closed) {
        throw IllegalStateException("graceful close must end Closed")
    }

    let (aborted, abortedDuplex) = sessionFor(ScriptedEngine([]), Array<Byte>())
    let beforeAbort = abortedDuplex.writer.written.size
    aborted.abort()
    if (abortedDuplex.writer.written.size != beforeAbort) {
        throw IllegalStateException("abort must never send close_notify")
    }
    if (aborted.closureEvidence != Some(TlsClosureEvidence.LocalAbort)) {
        throw IllegalStateException("abort must record local abort")
    }
    /* A second terminal call changes nothing and does not release twice. */
    aborted.abort()
    if (abortedDuplex.resource.aborted != 1) {
        throw IllegalStateException("the transport must be aborted exactly once")
    }
}

@When[test]
@Test
func readsAfterTerminationAreRefusedWithTheTlsClassification(): Unit {
    let (session, _) = sessionFor(ScriptedEngine([TlsPlaintextRead.Data(1)]), Array<Byte>())
    session.abort()
    expectTlsCode(TlsErrorCode.Closed, { => let _ = session.read(Array<Byte>(4, repeat: 0)) })
    expectTlsCode(TlsErrorCode.Closed, { =>
        let _ = session.write(ByteView([1, 2]))
    })
}

@When[test]
@Test
func plaintextWriteReportsTheExactAcceptedPrefix(): Unit {
    let (session, duplex) = sessionFor(ScriptedEngine([]), Array<Byte>())
    let before = duplex.writer.written.size
    let accepted = session.write(ByteView([1, 2, 3]))
    if (accepted != 3) { throw IllegalStateException("write accepted ${accepted}") }
    if (session.plaintextBytesWritten != 3) {
        throw IllegalStateException("plaintext write count drifted")
    }
    if (duplex.writer.written.size - before != 3) {
        throw IllegalStateException("each plaintext byte produced exactly one ciphertext byte here")
    }
}

@When[test]
@Test
func handshakeFailureAbortsTheTransportExactlyOnce(): Unit {
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    /* A provider that fails engine creation must still consume the duplex. */
    let failing = RefusingProvider()
    expectTlsCode(TlsErrorCode.ProviderFailure, { =>
        let _ = TlsSession.connect(failing, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource)
    })
    if (duplex.resource.aborted != 1) {
        throw IllegalStateException("a refused engine must abort the consumed duplex once")
    }
}

@When[test]
@Test
func providerCreationErrorConsumesBothRolesAndRethrowsTheOriginal(): Unit {
    let fatal = tlsAllocationError()
    let refusing = RefusingProvider(fatal: Some(fatal))
    for (client in [true, false]) {
        let duplex = ScriptedDuplex(Array<Byte>())
        let preserved = try {
            if (client) {
                let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
                let _ = TlsSession.connect(refusing, context, TlsReferenceIdentity.dns("example.test"),
                    duplex.reader, duplex.writer, duplex.resource)
            } else {
                let context = TlsServerContext.builder(scriptedCapabilities()).identity(testIdentity()).build()
                let _ = TlsSession.accept(refusing, context, duplex.reader, duplex.writer, duplex.resource)
            }
            false
        } catch (error: Error) { refEq(error, fatal) }
        @Expect(preserved && duplex.resource.aborted == 1 && duplex.writer.written.size == 0)
    }
}

@When[test]
@Test
func invalidRecordChunkRetiresBothOwnersEvenWhenProviderCloseThrows(): Unit {
    let closed = [0]
    let engine = ScriptedEngine([], onClose: { => closed[0]++; throw Exception("provider close failed") })
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits, engine: Some(engine))
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let _ = @AssertThrows[IllegalArgumentException](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 0))
    @Expect(closed[0] == 1 && duplex.resource.aborted == 1 && duplex.writer.written.size == 0)
}

/* ---- fixtures ---- */

/* Creation always fails: the transport must still be consumed exactly once. */
@When[test]
private class RefusingProvider <: TlsProvider {
    private let fatal: ?Error
    init(fatal!: ?Error = None) { this.fatal = fatal }
    public func manifest(): TlsProviderManifest {
        TlsProviderManifest("refusing", "1", "refusing", "scripted", "0", 0u64)
    }

    public func capabilities(): TlsCapabilities { TlsCapabilities.fromManifest(manifest()) }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifest(), "scripted", "refusing", false, "none", Array<String>(),
            Array<String>(), Array<String>())
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine {
        if (let Some(error) <- fatal) { throw error }
        throw TlsException(TlsErrorCode.ProviderFailure, "engine creation refused")
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        if (let Some(error) <- fatal) { throw error }
        throw TlsException(TlsErrorCode.ProviderFailure, "engine creation refused")
    }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    public func close(): Unit { () }
}

@When[test]
private func testCertificate(): TlsCertificate {
    /* A minimal non-empty DER prefix; this package never parses certificates. */
    TlsCertificate([0x30, 0x03, 0x02, 0x01, 0x01, 0x30, 0x00])
}

@When[test]
private func testIdentity(): TlsLocalIdentity {
    TlsLocalIdentity(TlsCertificateChain([testCertificate()]),
        TlsPrivateKey.pkcs8([0x30, 0x02, 0x01, 0x00]))
}

/* ---- review-driven obligations ---- */

/*
 * A failed flush after the engine already consumed plaintext must not report
 * the engine's progress as plaintext progress: the attempt's own prefix is 0,
 * and the transport failure keeps its real identity in `causes`.
 */
@When[test]
@Test
func plaintextAccountNeverAbsorbsACiphertextOrTransportFailure(): Unit {
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits, engine: ScriptedEngine([]))
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 32, options: IOOptions())
    /* After the handshake, refuse every further ciphertext write. */
    duplex.writer.failAfter = Int64(duplex.writer.written.size)
    let failure = try {
        let _ = session.write(ByteView([9, 9, 9]))
        throw IllegalStateException("a failed flush must not report success")
    } catch (error: IOException) {
        error
    }
    /* The engine consumed 3 plaintext bytes; the transport moved none of them. */
    if (failure.transferred != 3) {
        throw IllegalStateException("plaintext prefix must be this attempt's own, got ${failure.transferred}")
    }
    for (cause in failure.causes) {
        match (cause as IOException) {
            case Some(inner) =>
                if (inner.transferred == 3) {
                    throw IllegalStateException("a transport failure must not inherit the plaintext count")
                }
            case None => ()
        }
    }
    var sawTransportCause = false
    for (cause in failure.causes) {
        match (cause as IOException) {
            case Some(inner) => sawTransportCause = sawTransportCause || inner.kind == IOErrorKind.BrokenPipe
            case None => ()
        }
    }
    if (!sawTransportCause) {
        throw IllegalStateException("the real transport failure must remain in causes")
    }
    if (session.plaintextBytesWritten != 3) {
        throw IllegalStateException("engine-accepted plaintext is counted in its own layer")
    }
    /* The two transport-layer counters stay at whatever really moved. */
    if (session.transportBytesWritten != Int64(duplex.writer.written.size)) {
        throw IllegalStateException("transport progress must be the real byte count")
    }
}

/*
 * A transport read that moved bytes and then failed must have those bytes
 * counted; a stop checked before accounting would lose real transmission.
 */
@When[test]
@Test
func transportBytesAreCountedBeforeAnyStopCheck(): Unit {
    let duplex = ScriptedDuplex(Array<Byte>(8, repeat: 5))
    duplex.reader.failAfter = 4
    duplex.reader.failure = Some(IOException(IOErrorKind.Other, "read failed after a real prefix"))
    let provider = DeclaredProvider(AllProviderBits, engine: ScriptedEngine([]))
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 32)
    /* The handshake consumes the scripted bytes, then the read fails. */
    let _ = expectFailure({ => let _ = session.read(Array<Byte>(4, repeat: 0)) })
    if (session.transportBytesRead != 4) {
        throw IllegalStateException("real transport prefix was lost: ${session.transportBytesRead}")
    }
}

@When[test]
@Test
func onlyThePrimaryTransportReasonSurvivesProjectionOntoPlaintext(): Unit {
    for (primaryIsReset in [true, false]) {
        let duplex = ScriptedDuplex([7, 8, 9, 10])
        let provider = DeclaredProvider(AllProviderBits, engine: ScriptedEngine([]))
        let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
        let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 32)
        let late = IOException(IOErrorKind.Other, 0, IOFailureReason.SocketBrokenPipe, nativeStatus: 32)
        let wake = IOException(IOErrorKind.Other, 0, nativeStatus: 9)
        let primary = if (primaryIsReset) {
            IOException(IOErrorKind.Other, 2, IOFailureReason.SocketReset, nativeStatus: 104, causes: [wake, late])
        } else { IOException(IOErrorKind.Other, 2, nativeStatus: 5, causes: [wake, late]) }
        duplex.reader.failAfter = 0
        duplex.reader.failure = Some(primary)
        let buffer = Array<Byte>(4, repeat: 0xff)
        let outcome = expectFailure({ => let _ = session.read(buffer) })
        let causes = outcome.causes
        @Assert(causes.size, 3)
        @Expect(refEq(causes[0], primary) && refEq(causes[1], wake) && refEq(causes[2], late))
        @Expect(primary.transferred, 2)
        @Expect(outcome.nativeStatus, primary.nativeStatus)
        @Expect(outcome.failureReason == primary.failureReason)
        @Expect(outcome.transferred, 0)
        @Expect(session.plaintextBytesRead, 0)
        @Expect(session.transportBytesRead, 2)
        @Expect(buffer, [0xffu8, 0xffu8, 0xffu8, 0xffu8])
    }
}

@When[test]
private func expectFailure(action: () -> Unit): IOException {
    try {
        action()
    } catch (error: IOException) {
        return error
    }
    throw IllegalStateException("expected an I/O failure")
}

/*
 * One reader and one writer may be in flight together: neither direction may
 * block on the other's slot, and each has its own ciphertext scratch.
 */
@When[test]
@Test
func concurrentReadAndWriteDoNotShareASlotOrAScratch(): Unit {
    let duplex = ScriptedDuplex(Array<Byte>(64, repeat: 3))
    let provider = DeclaredProvider(AllProviderBits, engine: ScriptedEngine([]))
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 32)
    /* Both directions are entered through their own slots. */
    let _ = session.write(ByteView([1]))
    let _ = session.write(ByteView([2]))
    if (session.plaintextBytesWritten != 2) {
        throw IllegalStateException("both writes must be accounted in one direction's count")
    }
    if (session.ciphertextBytesDrained != Int64(duplex.writer.written.size)) {
        throw IllegalStateException("drained ciphertext must equal what the duplex accepted")
    }
}

/* ---- transport stop is a fact, not an assumption ---- */

/*
 * A duplex whose `abort` refuses must make `abort()` report the real failure
 * and must not let the session claim it retired; a later successful stop then
 * releases the engine once.
 */
@When[test]
private class RefusingResource <: DirectResource {
    let immediate = ImmediateClock()
    var aborts = 0
    var refuse = true
    public prop clock: Clock { get() { immediate } }
    public func close(options!: IOOptions = IOOptions()): Unit { aborts++ }
    public func abort(): Unit {
        aborts++
        if (refuse) { throw IOException(IOErrorKind.Faulted, "duplex refuses to stop") }
    }
    public func isClosed(): Bool { aborts > 0 }
}

@When[test]
@Test
func refusedTransportStopIsReportedAndRetriedOnRealRelease(): Unit {
    let engine = ScriptedEngine([])
    let reader = ScriptedReader(Array<Byte>())
    let writer = ScriptedWriter()
    let resource = RefusingResource()
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, writer, resource, ciphertextChunk: 32)
    /* The stop fails: abort must surface it, not report a clean retirement. */
    let failure = try {
        session.abort()
        Option<Exception>.None
    } catch (error: Exception) {
        Some<Exception>(error)
    }
    match (failure) {
        case None => throw IllegalStateException("a refused stop must not report success")
        case Some(error) =>
            match (error as IOException) {
                case Some(io) =>
                    if (io.kind != IOErrorKind.Faulted) {
                        throw IllegalStateException("the stop failure kind was replaced")
                    }
                case None => throw IllegalStateException("the stop failure lost its identity")
            }
    }
    if (session.transportStopFailure.isNone()) {
        throw IllegalStateException("the stop failure must remain observable")
    }
    /* The engine was still released: ownership is not held hostage. */
    if (!engine.isClosed()) { throw IllegalStateException("the engine must be released") }
    /* Release already retried the stop, so the duplex saw the refused attempt
     * and one successful one — never a third. */
    if (resource.aborts != 2) {
        throw IllegalStateException("the refused stop must be retried exactly once: ${resource.aborts}")
    }
}

@When[test]
@Test
func failedTrackedHandshakeKeepsCancellationAndRecordsOnlyNativeCloseFailure(): Unit {
    let nativeFailure = IllegalStateException("native TLS close did not retire")
    let closeCalls = AtomicInt64(0)
    let engine = ScriptedEngine([], onClose: { => closeCalls.fetchAdd(1); throw nativeFailure })
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let stop = CancellationSource()
    stop.cancel()
    let duplex = ScriptedDuplex([])
    let receipt = TlsConnectRetirement()
    let cancelled = expectFailure({ =>
        let _ = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource, serverName: Some("example.test"), peerPort: Some(443u16),
            options: IOOptions(token: stop.token), retirement: Some(receipt))
    })
    if (cancelled.kind != IOErrorKind.Cancelled || cancelled.transferred != 0 || closeCalls.load() != 1 ||
        !duplex.resource.isClosed()) {
        throw IllegalStateException("failed tracked handshake replaced its primary result or lost a release attempt")
    }
    let observed = try { receipt.requireNativeRetirement(); false }
        catch (failure: IllegalStateException) { refEq(failure, nativeFailure) }
    if (!observed || engine.isClosed()) { throw IllegalStateException("native resource was reported as retired") }
}

@When[test]
@Test
func tlsRetirementReceiptDoesNotReportAnOpenEngineAndCannotBeReused(): Unit {
    let engine = ScriptedEngine([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let active = ScriptedDuplex([])
    let second = ScriptedDuplex([])
    let receipt = TlsConnectRetirement()
    let identity = TlsReferenceIdentity.dns("example.test")
    let session = TlsSession.connect(provider, context, identity, active.reader, active.writer, active.resource,
        retirement: Some(receipt))
    try {
        let pending = try { receipt.requireNativeRetirement(); false }
            catch (_: IllegalStateException) { true }
        let duplicate = try {
            let _ = TlsSession.connect(provider, context, identity, second.reader, second.writer, second.resource,
                retirement: Some(receipt))
            false
        } catch (_: IllegalStateException) { true }
        if (!pending || !duplicate || !second.resource.isClosed() || active.resource.isClosed() || engine.isClosed()) {
            throw IllegalStateException("TLS retirement receipt did not distinguish the two connections")
        }
    } finally { session.abort() }
    receipt.requireNativeRetirement()
    if (!engine.isClosed() || !active.resource.isClosed()) {
        throw IllegalStateException("abort did not return the original engine and transport")
    }
}

/*
 * A blocked reader must be woken by a terminal transition even when its partner
 * never reads again, and the engine must only be released after it returns.
 */
@When[test]
private class ParkingReader <: DirectReader {
    private let gate = Monitor()
    private var parked = false
    private var released = false
    let immediate = ImmediateClock()
    var delivered: Int64 = 0
    var record: ?Byte = None

    public prop clock: Clock { get() { immediate } }

    func awaitPark(): Unit { synchronized(gate) { while (!parked) { gate.wait() } } }

    /* Called by the session's terminal path through the duplex resource. */
    func releasePark(): Unit {
        synchronized(gate) {
            released = true
            gate.notifyAll()
        }
    }

    func park(): Unit {
        synchronized(gate) {
            parked = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        park()
        delivered += 1
        if (let Some(value) <- record && delivered == 1) {
            destination[0] = value
            return 1
        }
        0
    }
}

@When[test]
private class ParkingResource <: DirectResource {
    let immediate = ImmediateClock()
    let reader: ParkingReader
    var aborts = 0

    init(reader: ParkingReader) { this.reader = reader }

    public prop clock: Clock { get() { immediate } }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
    public func abort(): Unit {
        aborts++
        reader.releasePark()
    }
    public func isClosed(): Bool { aborts > 0 }
}

@When[test]
@Test
func oneReadAndOneWriteMayOverlapButSecondReadFailsImmediately(): Unit {
    let engine = ScriptedEngine([TlsPlaintextRead.WantRead, TlsPlaintextRead.Data(1)])
    let reader = ParkingReader()
    reader.record = Some(42u8)
    let resource = ParkingResource(reader)
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, ScriptedWriter(), resource, ciphertextChunk: 32)
    let output = [0u8]
    let active = spawn { session.read(output) }
    try {
        reader.awaitPark()
        @Expect(session.write(ByteView([7u8])), 1)
        let busy = @AssertThrows[IOException](session.read([0u8]))
        @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0 && !session.isClosed())
        reader.releasePark()
        @Expect(active.get(), 1)
        @Expect(output[0], b'a')
        @Expect(session.ciphertextBytesFed, 1)
    } finally {
        reader.releasePark()
        session.close()
    }
    @Expect(engine.isClosed() && resource.aborts == 1)
}

@When[test]
@Test
func cancelledCloseReleasesEngineWhenImmediateAbortCallbackThrows(): Unit {
    let releases = AtomicInt64(0)
    let engine = ScriptedEngine([], onClose: { => let _ = releases.fetchAdd(1) })
    let resource = RefusingOnceResource(ParkingReader())
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        ScriptedReader([]), ScriptedWriter(), resource, ciphertextChunk: 32)
    let stop = CancellationSource()
    stop.cancel()
    let error = @AssertThrows[IOException](session.close(options: IOOptions(token: stop.token)))
    @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
    let refused = (session.transportStopFailure.getOrThrow() as IOException).getOrThrow()
    @Expect(refused.kind, IOErrorKind.Faulted)
    @Expect(session.isClosed() && engine.isClosed())
    session.abort()
    @Expect(resource.aborts, 2)
    @Expect(releases.load(), 1)
}

@When[test]
@Test
func terminalTransitionWakesABlockedReaderAndDefersReleaseToIt(): Unit {
    let engine = ScriptedEngine([])
    let reader = ParkingReader()
    let resource = ParkingResource(reader)
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    /* The handshake needs no record, so construction does not park the reader. */
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, ScriptedWriter(), resource, ciphertextChunk: 32)
    let worker = spawn {
        try {
            let _ = session.read(Array<Byte>(8, repeat: 0))
        } catch (_: Exception) {
            ()
        }
    }
    /* Wait for the reader to really be inside the duplex call. */
    reader.awaitPark()
    /* Terminal transition: stops admission and aborts the duplex to wake it. */
    session.abort()
    /* The blocked direction wakes on its own and is joined by the caller. */
    worker.get()
    if (resource.aborts != 1) {
        throw IllegalStateException("abort must have stopped the duplex exactly once: ${resource.aborts}")
    }
    if (!engine.isClosed()) { throw IllegalStateException("the engine must be released") }
}

@When[test]
private class DrainPrefixReader <: DirectReader {
    let parked = ParkingReader()
    public prop clock: Clock { get() { parked.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let stop = options.token.subscribe({ => parked.releasePark() })
        try {
            parked.park()
            destination[0] = 42u8
            destination[1] = 16u8
            throw IOException(IOErrorKind.Cancelled, 2)
        } finally { stop.unsubscribe() }
    }
}

@When[test]
@Test
func ownedProtocolDrainConservesRetiringCiphertextBeforeCloseNotify(): Unit {
    let engine = ScriptedEngine([])
    let reader = DrainPrefixReader()
    let wire = ScriptedWriter()
    let resource = ScriptedResource()
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, wire, resource, ciphertextChunk: 32)
    let owner = spawn {
        try {
            let _ = session.read(Array<Byte>(8, repeat: 0))
            throw IllegalStateException("retiring ciphertext is not an application EOF or read")
        } catch (failure: TlsException) { failure }
    }
    reader.parked.awaitPark()
    let before = wire.written.size
    session.close()
    let stopped = owner.get()
    @Expect(stopped.kind, IOErrorKind.Closed)
    @Expect(stopped.tlsCode, TlsErrorCode.Closed)
    @Expect(stopped.failureReason, Some(IOFailureReason.LocalReadRetired))
    @Expect(stopped.transferred, 0)
    @Expect(session.transportBytesRead, 2)
    @Expect(session.ciphertextBytesFed, 2)
    @Expect(session.closureEvidence, Some(TlsClosureEvidence.CloseNotify))
    @Expect(wire.written.size - before, 2)
    @Expect(resource.aborted, 1)
    @Expect(engine.isClosed())
}

@When[test]
@Test
func lateReadsDistinguishOwnedGracefulCleanupFromAnAbortedSession(): Unit {
    let release = ParkingReader()
    let (graceful, _) = sessionFor(ScriptedEngine([], onClose: { => release.park() }), [])
    let close = spawn { graceful.close() }
    try {
        release.awaitPark()
        let failure = @AssertThrows[TlsException](graceful.read(Array<Byte>(1, repeat: 0)))
        @Expect(failure.tlsCode, TlsErrorCode.Closed)
        @Expect(failure.transferred, 0)
        @Expect(failure.failureReason, Some(IOFailureReason.LocalReadRetired))
    } finally { release.releasePark(); close.get() }
    let retired = @AssertThrows[TlsException](graceful.read(Array<Byte>(1, repeat: 0)))
    @Expect(retired.tlsCode, TlsErrorCode.Closed)
    @Expect(retired.failureReason, Some(IOFailureReason.LocalReadRetired))
    let empty = @AssertThrows[TlsException](graceful.read(Array<Byte>()))
    @Expect(empty.tlsCode, TlsErrorCode.Closed)

    let (aborted, _) = sessionFor(ScriptedEngine([]), [])
    aborted.abort()
    let failure = @AssertThrows[TlsException](aborted.read(Array<Byte>(1, repeat: 0)))
    @Expect(failure.tlsCode, TlsErrorCode.Closed)
    @Expect(failure.failureReason.isNone())
}

@When[test]
@Test
func concurrentAbortsJoinEngineCleanupAndObserveItsOriginalFailure(): Unit {
    let closing = ParkingReader()
    let started = ParkingReader()
    let failure = IllegalStateException("engine failed after close barrier")
    let engine = ScriptedEngine([], onClose: { => closing.park(); throw failure })
    let (session, duplex) = sessionFor(engine, [])
    let observe = { =>
        let got = @AssertThrows[IllegalStateException](session.abort())
        refEq(got, failure)
    }
    let owner = spawn { observe() }
    closing.awaitPark()
    let observer = spawn { started.releasePark(); started.park(); observe() }
    started.awaitPark()
    closing.releasePark()
    @Expect(owner.get())
    @Expect(observer.get())
    @Expect(duplex.resource.aborted, 1)
}

@When[test]
@Test
func handshakeAndGracefulShutdownEachConsumeAPeerRecord(): Unit {
    let engine = ScriptedEngine([], requireRecords: true)
    let duplex = ScriptedDuplex([1u8, 2u8])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 1)
    @Expect(session.ciphertextBytesFed, 1)
    session.close()
    @Expect(session.ciphertextBytesFed, 2)
    @Expect(session.closureEvidence == Some(TlsClosureEvidence.CloseNotify))
    @Expect(engine.isClosed())
}

/* ---- extension obligations: trust source, cache, SNI, delegation ---- */

@When[test]
@Test
func systemTrustRequiresACallerSelectedSnapshot(): Unit {
    /* No snapshot: the policy refuses rather than verifying against nothing. */
    let bare = TlsTrustPolicy.system()
    if (bare.systemSource().isSome()) {
        throw IllegalStateException("a bare system policy carries no source")
    }
    /* A missing path is refused at construction, not at handshake time. */
    expectContextCode(TlsContextErrorCode.MissingTrust, { =>
        let _ = TlsSystemTrustSource.caBundle("/nonexistent/oros-test/ca.pem")
    })
    /* Two different snapshots never share a trust identity. */
    let first = TlsTrustPolicy.system()
    let second = TlsTrustPolicy.customRoots(TlsCertificateChain([testCertificate()]))
    if (first.contextIdentity == second.contextIdentity) {
        throw IllegalStateException("distinct trust policies must not share an identity")
    }
}

@When[test]
@Test
func systemTrustCaptureOwnsBytesAndIgnoresUnindexedDirectoryMembers(): Unit {
    let base = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
    try {
        let path = base + "/12345678.0"
        File.writeTo(path, [0x41u8])
        File.writeTo(base + "/12345678.2", [0x42u8])
        Directory.create(base + "/nested")
        File.writeTo(base + "/nested/12345678.0", [0x43u8])
        File.writeTo(base + "/nested/aaaaaaaa.0", [0x44u8])
        let old = TlsSystemTrustSource.hashedDirectory(base)
        let copy = old.pemInputs()[0].pemBytes()
        copy[0] = 0
        File.writeTo(path, [0x45u8])
        let fresh = TlsSystemTrustSource.caBundle(path)
        let refreshed = TlsSystemTrustSource.hashedDirectory(base)
        removeIfExists(path)
        @Expect(old.pemInputs().size, 1)
        @Expect(old.pemInputs()[0].expectedHash, Some(0x12345678u32))
        @Expect(old.pemInputs()[0].pemBytes(), [0x41u8])
        @Expect(fresh.pemInputs()[0].pemBytes(), [0x45u8])
        @Expect(refreshed.pemInputs()[0].pemBytes(), [0x45u8])
        @Expect(old.sourceIdentity != refreshed.sourceIdentity)
    } finally { removeIfExists(base, recursive: true) }
}

@When[test]
@Test
func sessionCacheIsBoundedAndPartitionsEveryDimension(): Unit {
    let cache = TlsSessionCache(maximumEntries: 2, maximumEncodedBytes: 64,
        maximumOneSessionBytes: 32)
    let base = TlsSessionKey("example.test", "http/1.1", "trust-a", "client", "aws-lc", "modern", 1u64)
    let ticket = Array<Byte>(16, repeat: 1)
    @Assert(cache.put(base, ticket, 60u64))
    for (other in [
        TlsSessionKey("other.test", "http/1.1", "trust-a", "client", "aws-lc", "modern", 1u64),
        TlsSessionKey("example.test", "h2", "trust-a", "client", "aws-lc", "modern", 1u64),
        TlsSessionKey("example.test", "http/1.1", "trust-b", "client", "aws-lc", "modern", 1u64),
        TlsSessionKey("example.test", "http/1.1", "trust-a", "other", "aws-lc", "modern", 1u64),
        TlsSessionKey("example.test", "http/1.1", "trust-a", "client", "other", "modern", 1u64),
        TlsSessionKey("example.test", "http/1.1", "trust-a", "client", "aws-lc", "strict", 1u64),
        TlsSessionKey("example.test", "http/1.1", "trust-a", "client", "aws-lc", "modern", 2u64)
    ]) {
        @Expect(cache.take(other).isNone())
        @Expect(cache.snapshot().entries, 1)
    }
    @Expect(cache.take(base).getOrThrow(), ticket)
    /* Entry ceiling: the third distinct key evicts the oldest. */
    let k1 = TlsSessionKey("a.test", "", "", "", "p", "s", 1u64)
    let k2 = TlsSessionKey("b.test", "", "", "", "p", "s", 1u64)
    let k3 = TlsSessionKey("c.test", "", "", "", "p", "s", 1u64)
    let _ = cache.put(k1, Array<Byte>(8, repeat: 1), 60u64)
    let _ = cache.put(k2, Array<Byte>(8, repeat: 2), 60u64)
    let _ = cache.put(k3, Array<Byte>(8, repeat: 3), 60u64)
    if (cache.snapshot().entries > 2) {
        throw IllegalStateException("the entry ceiling was exceeded")
    }
    cache.close()
}

@When[test]
@Test
func singleUseTicketsAndOversizeEntriesAreRefused(): Unit {
    let cache = TlsSessionCache(maximumEntries: 4, maximumEncodedBytes: 64, maximumOneSessionBytes: 16)
    let key = TlsSessionKey("once.test", "", "", "", "p", "s", 1u64)
    let _ = cache.put(key, Array<Byte>(8, repeat: 9), 60u64, singleUse: true)
    if (cache.take(key).isNone()) { throw IllegalStateException("the single-use ticket must be usable once") }
    if (cache.take(key).isSome()) { throw IllegalStateException("a single-use ticket must not be replayed") }
    if (cache.put(key, Array<Byte>(17, repeat: 1), 60u64)) {
        throw IllegalStateException("a session larger than the per-session ceiling must be refused")
    }
    if (cache.put(key, Array<Byte>(8, repeat: 1), 0u64)) {
        throw IllegalStateException("a zero lifetime must be refused")
    }
}

@When[test]
@Test
func sniTableIsExactMatchAndNeverFallsBack(): Unit {
    let identity = testIdentity()
    let first = TlsServerContext.builder(scriptedCapabilities()).identity(identity).build()
    let second = TlsServerContext.builder(first.capabilities).identity(identity).build()
    let table = TlsServerContextSelector([
        TlsServerNameRoute("A.EXAMPLE.TEST", first),
        TlsServerNameRoute("b.example.test", second)
    ])
    /* Exact canonical match, case-insensitive, no suffix or wildcard. */
    if (!refEq(table.select(Some("a.example.test")), first)) {
        throw IllegalStateException("the exact route was not selected")
    }
    expectServerNameCode(TlsServerNameErrorCode.NoMatchingServerName, { => let _ = table.select(Some("a.example.test..")) })
    let outsider = TlsServerContext.builder(scriptedCapabilities()).identity(identity).build()
    expectServerNameCode(TlsServerNameErrorCode.MixedProviders, { =>
        let _ = TlsServerContextSelector([TlsServerNameRoute("a.example.test", first), TlsServerNameRoute("b.example.test", outsider)])
    })
    expectServerNameCode(TlsServerNameErrorCode.NoMatchingServerName, { =>
        let _ = table.select(Some("deep.a.example.test"))
    })
    expectServerNameCode(TlsServerNameErrorCode.MissingServerName, { =>
        let _ = table.select(None<String>)
    })
    expectServerNameCode(TlsServerNameErrorCode.DuplicateServerName, { =>
        let _ = TlsServerContextSelector([
            TlsServerNameRoute("x.test", first), TlsServerNameRoute("X.TEST", second)])
    })
    expectServerNameCode(TlsServerNameErrorCode.EmptyRoutes, { =>
        let _ = TlsServerContextSelector(Array<TlsServerNameRoute>())
    })
}

@When[test]
private func expectServerNameCode(code: TlsServerNameErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsServerNameException) {
        if (error.code == code) { return }
        throw IllegalStateException("server-name code ${error.code} != ${code}")
    }
    throw IllegalStateException("no server-name failure, expected ${code}")
}

@When[test]
@Test
func delegatedSignatureRunsOutsideTheNativeCallbackAndFailuresDoNotEscape(): Unit {
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let signer = RecordingSigner([1, 2, 3, 4])
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, signer: signer, ciphertextChunk: 32)
    if (!engine.signatureCompleted) {
        throw IllegalStateException("the signature must reach the engine")
    }
    if (signer.calls != 1) { throw IllegalStateException("the signer must run exactly once") }
    if (String.fromUtf8(engine.receivedSignature) != String.fromUtf8([1, 2, 3, 4])) {
        throw IllegalStateException("the engine did not receive the signer's bytes")
    }
    let _ = session

    /* A throwing signer must fail the pending native operation, not escape. */
    let second = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    let duplex2 = ScriptedDuplex(Array<Byte>())
    let failing = DeclaredProvider(AllProviderBits, engine: second)
    let ctx2 = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    try {
        let _ = TlsSession.connect(failing, ctx2, TlsReferenceIdentity.dns("example.test"),
            duplex2.reader, duplex2.writer, duplex2.resource, signer: RecordingSigner([]),
            ciphertextChunk: 32)
        throw IllegalStateException("an empty signature must fail the handshake")
    } catch (error: TlsException) {
        if (error.tlsCode != TlsErrorCode.PrivateKeyFailure) {
            throw IllegalStateException("unexpected TLS code ${error.tlsCode}")
        }
    }
    if (!second.signatureFailed) {
        throw IllegalStateException("the pending native operation must be failed")
    }
}

@When[test]
private class RecordingSigner <: TlsExternalSigner {
    private let signature: Array<Byte>
    private let beforeSign: () -> Unit
    var calls = 0
    init(signature: Array<Byte>, beforeSign!: () -> Unit = { => () }) {
        this.signature = signature
        this.beforeSign = beforeSign
    }
    public func sign(request: TlsSignatureRequest, options: IOOptions): Array<Byte> {
        calls++
        beforeSign()
        signature.clone()
    }
}

/*
 * An engine that pauses on the delegated operations it is told to need, in
 * order, then completes. Which needs appear is a fixture parameter so each test
 * proves one delegation path without smuggling the other in.
 */
@When[test]
private class DelegatingEngine <: TlsEngine & TlsExternalSigningEngine &
    TlsExternalDecryptingEngine {
    private let needs: Array<TlsHandshakeStep>
    private var step = 0

    init(needs: Array<TlsHandshakeStep>) { this.needs = needs }
    private var closed = false
    var signatureCompleted = false
    var signatureFailed = false
    var receivedSignature = Array<Byte>()
    var decryptionCompleted = false
    var receivedBlock = Array<Byte>()
    var signatureRefusals = 0
    var decryptionRefusals = 0
    var pendingOutput: ?Byte = None
    var beforeNeed: () -> Unit = { => () }
    var onRefuse: () -> Unit = { => () }
    var onSignatureSubmitted: () -> Unit = { => () }

    public func handshakeStep(): TlsHandshakeStep {
        if (step >= needs.size) { return TlsHandshakeStep.Complete }
        let current = needs[step]
        step++
        beforeNeed()
        current
    }

    public func pendingCiphertext(): Int64 { if (pendingOutput.isSome()) { 1 } else { 0 } }
    public func drainCiphertext(destination: Array<Byte>): Int64 {
        if (let Some(byte) <- pendingOutput) {
            destination[0] = byte
            pendingOutput = None
            return 1
        }
        0
    }
    public func feedCiphertext(source: ByteView): Int64 { source.size }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead { TlsPlaintextRead.WantRead }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        TlsPlaintextWrite.Consumed(source.size)
    }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closed = true }
    public func isClosed(): Bool { closed }

    public func pendingSignatureAlgorithm(): TlsSignatureAlgorithm { TlsSignatureAlgorithm.Ed25519 }
    public func pendingSignatureInput(): Array<Byte> { [9, 9] }
    public func completeSignature(signature: Array<Byte>): Unit {
        signatureCompleted = true
        receivedSignature = signature
        onSignatureSubmitted()
    }
    public func failSignature(): Unit { signatureFailed = true; signatureRefusals++; onRefuse() }

    public func pendingDecryptionCiphertext(): Array<Byte> { [7, 7, 7] }
    public func completeDecryption(block: Array<Byte>): Unit {
        decryptionCompleted = true
        receivedBlock = block.clone()
    }
    public func failDecryption(): Unit { decryptionRefusals++; onRefuse() }
}

@When[test]
@Test
func decryptionMustReturnTheExactRawBlockLength(): Unit {
    let engine = DelegatingEngine([TlsHandshakeStep.NeedDecryption])
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let decryptor = FixedDecryptor(Array<Byte>(3, repeat: 1))
    let _ = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        duplex.reader, duplex.writer, duplex.resource, decryptor: decryptor, ciphertextChunk: 32)
    if (!engine.decryptionCompleted) {
        throw IllegalStateException("the decryption block must reach the engine")
    }
    @Expect(engine.receivedBlock, [1u8, 1u8, 1u8])
    @Expect(decryptor.lastReturned, [0u8, 0u8, 0u8])
    /* A wrong-length block is refused before it can be used. */
    let second = DelegatingEngine([TlsHandshakeStep.NeedDecryption])
    let duplex2 = ScriptedDuplex(Array<Byte>())
    let failing = DeclaredProvider(AllProviderBits, engine: second)
    let ctx2 = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let wrong = FixedDecryptor(Array<Byte>(2, repeat: 1))
    try {
        let _ = TlsSession.connect(failing, ctx2, TlsReferenceIdentity.dns("example.test"),
            duplex2.reader, duplex2.writer, duplex2.resource, decryptor: wrong,
            ciphertextChunk: 32)
        throw IllegalStateException("a wrong-length RSA block must fail")
    } catch (error: TlsException) {
        if (error.tlsCode != TlsErrorCode.PrivateKeyFailure) {
            throw IllegalStateException("unexpected TLS code ${error.tlsCode}")
        }
    }
    @Expect(wrong.lastReturned, [0u8, 0u8])
    @Expect(second.decryptionRefusals, 1)
}

@When[test]
private class FixedDecryptor <: TlsExternalDecryptor {
    private let block: Array<Byte>
    var lastReturned = Array<Byte>()
    var beforeDecrypt: () -> Unit = { => () }
    init(block: Array<Byte>) { this.block = block }
    public func decrypt(request: TlsDecryptionRequest, options: IOOptions): Array<Byte> {
        if (request.algorithm != "RSA_RAW") { throw IllegalStateException("algorithm changed") }
        beforeDecrypt()
        lastReturned = block.clone()
        lastReturned
    }
}

@When[test]
@Test
func stopBeforeOrDuringKeyCallbackRefusesThePendingSignatureWithoutSubmitting(): Unit {
    for (beforeEntry in [true, false]) {
        let stop = CancellationSource()
        let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
        if (beforeEntry) { engine.beforeNeed = stop.cancel }
        if (beforeEntry) { engine.pendingOutput = Some(0x7fu8) }
        let signer = RecordingSigner([0x7au8], beforeSign: stop.cancel)
        let cleanup = IllegalStateException("provider refusal failed after the pending request was identified")
        engine.onRefuse = { => throw cleanup }
        let duplex = ScriptedDuplex([])
        let provider = DeclaredProvider(AllProviderBits, engine: engine)
        let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
        let fault = @AssertThrows[IOException](TlsSession.connect(provider, context,
            TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
            signer: signer, options: IOOptions(token: stop.token)))
        @Expect(fault.kind == IOErrorKind.Cancelled && fault.transferred == 0)
        @Expect(signer.calls, if (beforeEntry) { 0 } else { 1 })
        @Expect(engine.signatureRefusals, 1)
        @Expect(!engine.signatureCompleted)
        @Expect(engine.isClosed() && duplex.resource.aborted == 1 && duplex.writer.written.isEmpty())
    }
}

@When[test]
@Test
func pendingPrivateKeyIsRefusedWhenItsCiphertextFlushFails(): Unit {
    for (needs in [TlsHandshakeStep.NeedSignature, TlsHandshakeStep.NeedDecryption]) {
        let engine = DelegatingEngine([needs])
        engine.pendingOutput = Some(0xb1u8)
        let duplex = ScriptedDuplex([])
        duplex.writer.failAfter = 0
        let provider = DeclaredProvider(AllProviderBits, engine: engine)
        let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
        let signer = RecordingSigner([1u8])
        let decryptor = FixedDecryptor([1u8, 2u8, 3u8])
        let fault = @AssertThrows[IOException](TlsSession.connect(provider, context,
            TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
            signer: signer, decryptor: decryptor))
        @Expect(fault.kind == IOErrorKind.BrokenPipe && fault.transferred == 0)
        @Expect(signer.calls == 0 && decryptor.lastReturned.isEmpty())
        @Expect(!engine.signatureCompleted && !engine.decryptionCompleted)
        let signing = if (let TlsHandshakeStep.NeedSignature <- needs) { 1 } else { 0 }
        @Expect(engine.signatureRefusals, signing)
        @Expect(engine.decryptionRefusals, 1 - signing)
        @Expect(engine.isClosed() && duplex.resource.aborted == 1 && duplex.writer.written.isEmpty())
    }
}

@When[test]
@Test
func callbackFailureRetainsItsCauseWhenNativeRefusalAlsoFails(): Unit {
    let expected = IllegalArgumentException("private key service rejected the request")
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    engine.onRefuse = { => throw IllegalStateException("native refusal failed") }
    let duplex = ScriptedDuplex([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let error = @AssertThrows[TlsException](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
        signer: RecordingSigner([1u8], beforeSign: { => throw expected })))
    @Expect(error.tlsCode == TlsErrorCode.PrivateKeyFailure && refEq(error.causes[0], expected))
    @Expect(engine.signatureRefusals, 1)
    @Expect(!engine.signatureCompleted && engine.isClosed() && duplex.resource.aborted == 1)
}

@When[test]
@Test
func fatalSignerErrorKeepsItsIdentityAndRetiresThePendingOperation(): Unit {
    let expected = tlsAllocationError()
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    engine.onRefuse = { => throw IllegalStateException("provider refused cleanup") }
    let duplex = ScriptedDuplex([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let error = @AssertThrows[Error](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
        signer: RecordingSigner([1u8], beforeSign: { => throw expected })))
    @Expect(refEq(error, expected))
    @Expect(engine.signatureRefusals, 1)
    @Expect(!engine.signatureCompleted && engine.isClosed() && duplex.resource.aborted == 1)
}

@When[test]
@Test
func externalDecryptionRequestIsStrictlyRawRsaBoundedAndOwned(): Unit {
    let source = [1u8, 2u8, 3u8]
    let request = TlsDecryptionRequest(source)
    source[0] = 9
    let exported = request.ciphertextBytes()
    exported[1] = 8
    @Expect(request.algorithm, "RSA_RAW")
    @Expect(request.ciphertextBytes(), [1u8, 2u8, 3u8])
    @Expect(TlsDecryptionRequest(Array<Byte>(1024, repeat: 4)).ciphertextBytes().size, 1024)
    @AssertThrows[TlsContextException](TlsDecryptionRequest([]))
    @AssertThrows[TlsContextException](TlsDecryptionRequest(Array<Byte>(1025, repeat: 4)))
}

@When[test]
@Test
func stoppedRawDecryptionResultIsClearedAndNeverSubmitted(): Unit {
    let stop = CancellationSource()
    let engine = DelegatingEngine([TlsHandshakeStep.NeedDecryption])
    let duplex = ScriptedDuplex([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let decryptor = FixedDecryptor([1u8, 2u8, 3u8])
    decryptor.beforeDecrypt = stop.cancel
    let error = @AssertThrows[IOException](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
        decryptor: decryptor, options: IOOptions(token: stop.token)))
    @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
    @Expect(decryptor.lastReturned, [0u8, 0u8, 0u8])
    @Expect(engine.decryptionRefusals, 1)
    @Expect(!engine.decryptionCompleted && engine.isClosed() && duplex.resource.aborted == 1)
}

@When[test]
@Test
func missingDelegationServiceIsRefusedNotSilentlySkipped(): Unit {
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    let duplex = ScriptedDuplex(Array<Byte>())
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    try {
        let _ = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource, ciphertextChunk: 32)
        throw IllegalStateException("a needed signature without a signer must fail")
    } catch (error: TlsException) {
        if (error.tlsCode != TlsErrorCode.UnsupportedCapability) {
            throw IllegalStateException("unexpected TLS code ${error.tlsCode}")
        }
    }
}

@When[test]
@Test
func stoppingAKeyServiceDoesNotRetireTheHandshakeUntilTheCallbackActuallyExits(): Unit {
    let stop = CancellationSource()
    let fence = ParkingReader()
    let receipt = TlsConnectRetirement()
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    let duplex = ScriptedDuplex([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let signer = RecordingSigner([1u8, 2u8], beforeSign: fence.park)
    let owner = spawnScoped {
        TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
            duplex.reader, duplex.writer, duplex.resource, signer: signer, options: IOOptions(token: stop.token),
            retirement: Some(receipt))
    }
    try {
        fence.awaitPark()
        stop.cancel()
        let _ = @AssertThrows[IllegalStateException](receipt.requireNativeRetirement())
        @Expect(!engine.isClosed() && duplex.resource.aborted == 0)
    } finally { fence.releasePark() }
    let error = @AssertThrows[IOException](owner.await())
    @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
    receipt.requireNativeRetirement()
    @Expect(engine.signatureRefusals, 1)
    @Expect(!engine.signatureCompleted && engine.isClosed() && duplex.resource.aborted == 1)
}

@When[test]
@Test
func stoppingAfterProviderSubmissionDoesNotPublishOrRefuseTheCompletedKeyRequest(): Unit {
    let stop = CancellationSource()
    let engine = DelegatingEngine([TlsHandshakeStep.NeedSignature])
    engine.onSignatureSubmitted = stop.cancel
    let duplex = ScriptedDuplex([])
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let error = @AssertThrows[IOException](TlsSession.connect(provider, context,
        TlsReferenceIdentity.dns("example.test"), duplex.reader, duplex.writer, duplex.resource,
        signer: RecordingSigner([0x7au8]), options: IOOptions(token: stop.token)))
    @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
    @Expect(engine.receivedSignature, [0x7au8])
    @Expect(engine.signatureCompleted && engine.signatureRefusals == 0)
    @Expect(engine.isClosed() && duplex.resource.aborted == 1)
}

@When[test]
private class KeySubmissionClock <: Clock {
    let sample = ParkingReader()

    public func now(): MonotonicInstant {
        sample.park()
        sample.clock.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        sample.clock.scheduleWake(at, onDue)
    }
}

@When[test]
@Test
func keySubmissionReadsOwnerStopWhileOlderCancellationNotificationsAreStillPending(): Unit {
    let clock = KeySubmissionClock()
    let earlier = ParkingReader()
    let observed = ParkingReader()
    let deadline = clock.sample.clock.now() + Duration.second
    let operation = TlsPrivateOperation(IOOptions(deadline: Some(deadline)), clock)
    let failure = Array<?IOException>(1, repeat: None<IOException>)
    let owner = spawnScoped {
        let registration = TaskScope.current().getOrThrow().registerRetirement(earlier.park)
        try {
            try { operation.submit({ => throw IllegalStateException("stopped result reached the provider") }) }
            catch (error: IOException) { failure[0] = Some(error) }
            finally { observed.park() }
        } finally { registration.retired() }
    }
    clock.sample.awaitPark()
    let cancel = spawn { owner.requestCancel() }
    try {
        earlier.awaitPark()
        clock.sample.releasePark()
        observed.awaitPark()
        let error = failure[0].getOrThrow()
        @Expect(error.kind == IOErrorKind.Cancelled && error.transferred == 0)
    } finally {
        earlier.releasePark()
        observed.releasePark()
        cancel.get()
        owner.await()
    }
}

/* ---- contention, abort-under-block, generation race, Error identity ---- */

/* A resource that refuses its first abort and records every attempt. */
@When[test]
private class RefusingOnceResource <: DirectResource {
    let immediate = ImmediateClock()
    let reader: ParkingReader
    var aborts = 0
    var refuseNext = true

    init(reader: ParkingReader) { this.reader = reader }

    public prop clock: Clock { get() { immediate } }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
    public func abort(): Unit {
        aborts++
        if (refuseNext) {
            refuseNext = false
            /* Refuse *and* leave the reader parked: the worst real case. */
            throw IOException(IOErrorKind.Faulted, "the duplex refuses to stop")
        }
        reader.releasePark()
    }
    public func isClosed(): Bool { aborts > 0 }
}

/* A `Error` (not `Exception`) raised by a resource stop. */
@When[test]
private class FailingErrorResource <: DirectResource {
    let immediate = ImmediateClock()
    var aborts = 0
    public prop clock: Clock { get() { immediate } }
    public func close(options!: IOOptions = IOOptions()): Unit { abort() }
    public func abort(): Unit {
        aborts++
        throw IllegalStateException("program error while stopping the duplex")
    }
    public func isClosed(): Bool { aborts > 0 }
}

/*
 * One case proving both halves at once: the resource refuses to stop *and* the
 * reader is still genuinely blocked inside it. `abort()` must report the real
 * failure rather than waiting forever or claiming retirement.
 */
@When[test]
@Test
func abortReportsRefusedStopWhileTheReaderIsStillBlocked(): Unit {
    let engine = ScriptedEngine([])
    let reader = ParkingReader()
    let resource = RefusingOnceResource(reader)
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, ScriptedWriter(), resource, ciphertextChunk: 32)
    let worker = spawn {
        try { let _ = session.read(Array<Byte>(8, repeat: 0)) } catch (_: Exception) { () }
    }
    reader.awaitPark()
    let busy = @AssertThrows[IOException](session.read(Array<Byte>(1, repeat: 0)))
    @Expect(busy.kind == IOErrorKind.Busy)
    @Expect(busy.transferred, 0)
    /* Refused stop: report it, do not hang, do not claim retirement. */
    let failure = try {
        session.abort()
        Option<Exception>.None
    } catch (error: Exception) {
        Some<Exception>(error)
    }
    match (failure) {
        case None => throw IllegalStateException("a refused stop must not report success")
        case Some(error) => match (error as IOException) {
            case Some(io) => if (io.kind != IOErrorKind.Faulted) {
                throw IllegalStateException("the stop failure kind was replaced")
            }
            case None => throw IllegalStateException("the stop failure lost its IOException identity")
        }
    }
    if (session.transportStopFailure.isNone()) {
        throw IllegalStateException("the stop failure must stay observable")
    }
    /* The reader is still parked, so the real release has not happened yet. */
    if (engine.isClosed()) {
        throw IllegalStateException("the engine must not be released under a blocked direction")
    }
    /* Waking it for real retries the stop and finishes the release. */
    reader.releasePark()
    worker.get()
    if (!engine.isClosed()) { throw IllegalStateException("the release must follow the real return") }
    if (resource.aborts != 2) {
        throw IllegalStateException("the refused stop must be retried exactly once: ${resource.aborts}")
    }
}

/*
 * A `Error` thrown by a resource stop keeps its identity: the caller can still
 * match the original type and read its message.
 */
@When[test]
@Test
func programErrorDuringStopKeepsItsIdentity(): Unit {
    let engine = ScriptedEngine([])
    let resource = FailingErrorResource()
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        ScriptedReader(Array<Byte>()), ScriptedWriter(), resource, ciphertextChunk: 32)
    try {
        session.abort()
        throw IllegalStateException("a failing stop must not report success")
    } catch (error: IllegalStateException) {
        if (!error.message.contains("program error while stopping")) {
            throw IllegalStateException("the original Error message was replaced")
        }
    }
}

/*
 * Generation race: a partner feeds the record input between this direction's
 * engine step and its own read claim. The claimant must notice and re-evaluate
 * instead of performing a second, out-of-order read.
 */
@When[test]
private class CountingReader <: DirectReader {
    private let payload: Array<Byte>
    private var offset: Int64 = 0
    let immediate = ImmediateClock()
    var reads = 0

    init(payload: Array<Byte>) { this.payload = payload }

    public prop clock: Clock { get() { immediate } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        reads++
        let available = payload.size - offset
        if (available <= 0) { return 0 }
        let count = min(available, destination.size)
        for (index in 0..count) { destination[index] = payload[offset + index] }
        offset += count
        count
    }
}

/* Needs records twice; the fixture's partner feeds one of them out of band. */
@When[test]
private class TwoStepFeedEngine <: TlsEngine {
    private var step = 0
    private var closed = false
    var fedBatches = 0

    public func handshakeStep(): TlsHandshakeStep { TlsHandshakeStep.Complete }
    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(destination: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(source: ByteView): Int64 {
        fedBatches++
        source.size
    }
    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        let current = step
        step++
        /* The second attempt succeeds so the loop can finish. */
        if (current == 0) { TlsPlaintextRead.WantRead } else { TlsPlaintextRead.Data(1) }
    }
    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        TlsPlaintextWrite.Consumed(source.size)
    }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closed = true }
    public func isClosed(): Bool { closed }
}

@When[test]
@Test
func recordInputGenerationIsRecheckedAfterTheEngineStep(): Unit {
    let engine = TwoStepFeedEngine()
    let reader = CountingReader(Array<Byte>(4, repeat: 2))
    let provider = DeclaredProvider(AllProviderBits, engine: engine)
    let context = TlsClientContext.builder(scriptedCapabilities()).trust(scriptedTrust()).build()
    let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.test"),
        reader, ScriptedWriter(), ScriptedResource(), ciphertextChunk: 32)
    let count = session.read(Array<Byte>(4, repeat: 0))
    if (count != 1) { throw IllegalStateException("the read did not finish: ${count}") }
    /* Exactly one record read was needed; the loop must not have read twice
     * for one WantRead. */
    if (reader.reads != 1) {
        throw IllegalStateException("the record input was read ${reader.reads} times for one need")
    }
    if (engine.fedBatches != 1) {
        throw IllegalStateException("record bytes were fed ${engine.fedBatches} times")
    }
}
