/*
 * Provider-neutral W3 migration regressions for engine pumping, half-close
 * capability boundaries, PKCS#8 zeroization, external-key opacity and the
 * direct TlsProvider execution contract.
 *
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0):
 * src/internal/tls_engine/{connection,context,engine_pump,identity,m8_006,provider}_test.cj.
 */
package oros.tls

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.io.{DirectReader, DirectResource, DirectStream, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, SystemClock}
@When[test]
import std.collection.ArrayList
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

@When[test]
private class W3TestProvider <: TlsProvider & TlsExternalIdentityValidator {
    private let manifestValue: TlsProviderManifest
    private let engineFactory: () -> TlsEngine
    var expectedSpki: ?Array<Byte> = None
    var closed = false

    init(providerId: String, fingerprint: String, bits: UInt64, engineFactory: () -> TlsEngine) {
        manifestValue = TlsProviderManifest(providerId, "1.0", fingerprint, "test-backend", "0", bits)
        this.engineFactory = engineFactory
    }

    public func manifest(): TlsProviderManifest { manifestValue }

    public func capabilities(): TlsCapabilities { TlsCapabilities.fromManifest(manifestValue) }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        if (closed) { throw TlsException(TlsErrorCode.Closed, "test provider is closed") }
        TlsRuntimeSnapshot(manifestValue, "x86_64-unknown-linux-gnu", "test-build", false,
            "caller-supplied", ["1.3"], ["1.1"], ["custom-roots"])
    }

    public func validateExternalIdentity(_: TlsCertificate, key: TlsExternalKey): Unit {
        if (let Some(expected) <- expectedSpki && key.subjectPublicKeyInfoDer() != expected) {
            throw TlsException(TlsErrorCode.PrivateKeyFailure, "external SPKI does not match leaf")
        }
    }

    public func createClientEngine(context: TlsClientContext, _: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine {
        let _ = (serverName, peerPort)
        if (closed) { throw TlsException(TlsErrorCode.Closed, "test provider is closed") }
        if (!context.capabilities.manifest.sameProviderInstance(manifestValue)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "foreign client context")
        }
        engineFactory()
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        if (closed) { throw TlsException(TlsErrorCode.Closed, "test provider is closed") }
        if (!context.capabilities.manifest.sameProviderInstance(manifestValue)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "foreign server context")
        }
        engineFactory()
    }

    public func fillSecureRandom(output: Array<Byte>): Unit {
        if (closed) { throw TlsException(TlsErrorCode.Closed, "test provider is closed") }
        for (index in 0..output.size) { output[index] = UInt8((index + 1) & 0xff) }
    }

    public func close(): Unit { closed = true }
}

@When[test]
private class W3ChunkedTransport <: DirectReader & DirectWriter & DirectResource {
    private let incoming: Array<Byte>
    private var readOffset: Int64 = 0
    private let readChunk: Int64
    private let writeChunk: Int64
    let written = ArrayList<Byte>()
    var maxRequestedRead: Int64 = 0
    var maxRequestedWrite: Int64 = 0
    var readCalls: Int64 = 0
    var writeCalls: Int64 = 0
    var writeShutdowns: Int64 = 0
    var closed = false
    var aborted = false

    init(incoming: Array<Byte>, readChunk!: Int64 = 64, writeChunk!: Int64 = 64) {
        this.incoming = incoming
        this.readChunk = readChunk
        this.writeChunk = writeChunk
    }

    private let clockValue = SystemClock()
    public prop clock: Clock { get() { clockValue } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        readCalls++
        if (destination.size > maxRequestedRead) { maxRequestedRead = destination.size }
        let remaining = incoming.size - readOffset
        if (remaining <= 0) { return 0 }
        let count = min(min(destination.size, remaining), readChunk)
        for (index in 0..count) { destination[index] = incoming[readOffset + index] }
        readOffset += count
        count
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        options.checkActive(clock)
        writeCalls++
        if (source.size > maxRequestedWrite) { maxRequestedWrite = source.size }
        let count = min(source.size, writeChunk)
        for (index in 0..count) { written.add(source[index]) }
        count
    }

    public func writeShutdown(options!: IOOptions = IOOptions()): Unit {
        options.checkActive(clock)
        writeShutdowns++
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkActive(clock)
        closed = true
    }

    public func abort(): Unit {
        aborted = true
        closed = true
    }

    public func isClosed(): Bool { closed }
}

@When[test]
private class W3ScriptedPumpEngine <: TlsEngine {
    let fed = ArrayList<Byte>()
    private let outgoing = ArrayList<Byte>()
    private var stepNumber: Int64 = 0
    private var echoed = false
    var closeCalls: Int64 = 0

    public func handshakeStep(): TlsHandshakeStep {
        stepNumber++
        if (stepNumber == 1) {
            for (value in [1u8, 2u8, 3u8, 4u8, 5u8]) { outgoing.add(value) }
            return TlsHandshakeStep.WantWrite
        }
        if (fed.isEmpty()) { return TlsHandshakeStep.WantRead }
        for (value in [9u8, 8u8]) { outgoing.add(value) }
        TlsHandshakeStep.Complete
    }

    public func pendingCiphertext(): Int64 { outgoing.size }

    public func drainCiphertext(destination: Array<Byte>): Int64 {
        let count = min(min(destination.size, outgoing.size), 2)
        for (index in 0..count) { destination[index] = outgoing.remove(at: 0) }
        count
    }

    public func feedCiphertext(source: ByteView): Int64 {
        let count = min(source.size, 1)
        for (index in 0..count) { fed.add(source[index]) }
        count
    }

    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        if (!echoed) {
            echoed = true
            destination[0] = 0x5au8
            return TlsPlaintextRead.Data(1)
        }
        TlsPlaintextRead.PeerClosed
    }

    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        outgoing.add(source[0])
        TlsPlaintextWrite.Consumed(1)
    }

    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }

    public func close(): Unit { closeCalls++ }

    public func isClosed(): Bool { closeCalls > 0 }
}

@When[test]
private class W3BoundaryHandshakeEngine <: TlsEngine {
    private let stepResult: TlsHandshakeStep
    private let cancelOnStep: ?CancellationSource
    var steps: Int64 = 0
    var closeCalls: Int64 = 0

    init(stepResult: TlsHandshakeStep, cancelOnStep!: ?CancellationSource = None) {
        this.stepResult = stepResult
        this.cancelOnStep = cancelOnStep
    }

    public func handshakeStep(): TlsHandshakeStep {
        steps++
        if (let Some(source) <- cancelOnStep) { source.cancel() }
        stepResult
    }

    public func pendingCiphertext(): Int64 { 0 }
    public func drainCiphertext(_: Array<Byte>): Int64 { 0 }
    public func feedCiphertext(_: ByteView): Int64 { 0 }
    public func readPlaintext(_: Array<Byte>): TlsPlaintextRead { TlsPlaintextRead.PeerClosed }
    public func writePlaintext(_: ByteView): TlsPlaintextWrite { TlsPlaintextWrite.PeerClosed }
    public func shutdownStep(): TlsShutdownStep { TlsShutdownStep.Complete }
    public func close(): Unit { closeCalls++ }
    public func isClosed(): Bool { closeCalls > 0 }
}

@When[test]
private class W3NoopSigner <: TlsExternalSigner {
    var closed = false
    public func sign(_: TlsSignatureRequest, _: IOOptions): Array<Byte> { [0x30u8, 0x00u8] }
}

@When[test]
private func w3ClientContext(provider: TlsProvider): TlsClientContext {
    let anchor = TlsCertificate([0x30u8, 0x03u8, 0x02u8, 0x01u8, 0x01u8])
    TlsClientContext.builder(provider.capabilities())
        .trust(TlsTrustPolicy.customRoots(TlsCertificateChain([anchor])))
        .versions(TlsVersion.Tls13, TlsVersion.Tls13)
        .build()
}

@Test
func pumpHandlesWantReadWriteAndPartialIoWithBoundedBuffers(): Unit {
    let engine = W3ScriptedPumpEngine()
    let provider = W3TestProvider("oros-test", "pump", UInt64.Max, { => engine })
    let transport = W3ChunkedTransport([7u8, 6u8, 5u8], readChunk: 2, writeChunk: 2)
    let session = TlsSession.connect(provider, w3ClientContext(provider),
        TlsReferenceIdentity.dns("example.com"), transport, transport, transport, ciphertextChunk: 3)
    try {
        @Expect(transport.written.toArray(), [1u8, 2u8, 3u8, 4u8, 5u8, 9u8, 8u8])
        @Expect(engine.fed.toArray(), [7u8, 6u8])
        @Expect(transport.maxRequestedRead, 3)
        @Expect(transport.maxRequestedWrite <= 3)
        @Expect(session.ciphertextBytesDrained, 7)
        @Expect(session.ciphertextBytesFed, 2)
        @Expect(session.transportBytesWritten, 7)
        @Expect(session.transportBytesRead, 2)
    } finally {
        session.close()
        provider.close()
    }
}

@Test
func eofDuringHandshakeWantReadThrowsTruncationAndReleasesOnce(): Unit {
    let engine = W3BoundaryHandshakeEngine(TlsHandshakeStep.WantRead)
    let provider = W3TestProvider("oros-test", "eof", UInt64.Max, { => engine })
    let transport = W3ChunkedTransport(Array<Byte>())
    let retirement = TlsConnectRetirement()
    let error = @AssertThrows[TlsException](TlsSession.connect(provider, w3ClientContext(provider),
        TlsReferenceIdentity.dns("example.com"), transport, transport, transport, retirement: Some(retirement)))
    @Expect(error.tlsCode, TlsErrorCode.PeerClosedWithoutCloseNotify)
    @Expect(error.kind, IOErrorKind.UnexpectedEof)
    @Expect(error.transferred, 0)
    @Expect(engine.closeCalls, 1)
    @Expect(transport.aborted)
    @Expect(retirement.combinedRetirementConfirmed())
}

@Test
func cancellationAtHandshakeCompletionBoundaryPreventsPublication(): Unit {
    let stop = CancellationSource()
    let engine = W3BoundaryHandshakeEngine(TlsHandshakeStep.Complete, cancelOnStep: Some(stop))
    let provider = W3TestProvider("oros-test", "cancel-complete", UInt64.Max, { => engine })
    let transport = W3ChunkedTransport([1u8])
    let retirement = TlsConnectRetirement()
    let error = @AssertThrows[IOException](TlsSession.connect(provider, w3ClientContext(provider),
        TlsReferenceIdentity.dns("example.com"), transport, transport, transport,
        options: IOOptions(token: stop.token), retirement: Some(retirement)))
    @Expect(error.kind, IOErrorKind.Cancelled)
    @Expect(error.transferred, 0)
    @Expect(engine.steps, 1)
    @Expect(transport.readCalls, 0)
    @Expect(transport.writeCalls, 0)
    @Expect(engine.closeCalls, 1)
    @Expect(transport.aborted)
    @Expect(retirement.combinedRetirementConfirmed())
}

@Test
func tlsSessionExposesNoHalfCloseAndStaysOpenAcrossDuplexIo(): Unit {
    let engine = W3ScriptedPumpEngine()
    let provider = W3TestProvider("oros-test", "half-close", UInt64.Max, { => engine })
    let transport = W3ChunkedTransport([7u8, 6u8])
    let session = TlsSession.connect(provider, w3ClientContext(provider),
        TlsReferenceIdentity.dns("example.com"), transport, transport, transport)
    try {
        let opaque: Object = session
        @Expect(!(opaque is DirectStream))
        @Expect(!session.isClosed() && session.state == TlsConnectionState.Open)
        @Expect(session.write(ByteView([0xa5u8])), 1)
        let buffer = [0u8]
        @Expect(session.read(buffer), 1)
        @Expect(buffer[0], 0x5au8)
        @Expect(transport.writeShutdowns, 0)
        @Expect(!session.isClosed())
        session.close()
        @Expect(session.isClosed())
        @Expect(session.closureEvidence, Some(TlsClosureEvidence.CloseNotify))
    } finally {
        if (!session.isClosed()) { session.abort() }
    }
}

@Test
func capabilitiesNeverInferPlatformAdaptersFromProviderNames(): Unit {
    for (name in ["linux", "linux-system", "aws-lc", "darwin", "windows"]) {
        let empty = TlsCapabilities.fromManifest(TlsProviderManifest(name, "1", "fp", name, "0", 0u64))
        @Expect(!empty.supports(TlsCapability.SystemTrust))
        @Expect(!empty.supports(TlsCapability.CustomRoots))
        @Expect(!empty.supports(TlsCapability.HardwareKeys))
        @Expect(!empty.supports(TlsCapability.NetworkBinding))
        let allBits = TlsCapabilities.fromManifest(TlsProviderManifest(name, "1", "fp", name, "0", UInt64.Max),
            systemTrustAvailable: true)
        @Expect(allBits.supports(TlsCapability.SystemTrust))
        @Expect(!allBits.supports(TlsCapability.HardwareKeys))
        @Expect(!allBits.supports(TlsCapability.NetworkBinding))
    }
}

@Test
func pkcs8KeyCopiesZeroizesAndRejectsEmptyOrClosedUse(): Unit {
    let _ = @AssertThrows[IllegalArgumentException](TlsPrivateKey.pkcs8(Array<Byte>()))
    let raw: Array<Byte> = [0x30u8, 0x41u8, 0x02u8, 0x01u8]
    let key = TlsPrivateKey.pkcs8(raw)
    raw[0] = 0xffu8
    let (leaked, observed) = key.withPkcs8 { borrowed => (borrowed, borrowed.clone()) }
    @Expect(observed, [0x30u8, 0x41u8, 0x02u8, 0x01u8])
    @Expect(leaked, [0u8, 0u8, 0u8, 0u8])
    @Expect(!key.isClosed())
    key.close()
    @Expect(key.isClosed())
    let _ = @AssertThrows[IllegalStateException](key.withPkcs8 { b => b.size })
}

@Test
func localIdentityRetainsStableChainIdentityAndValidatesExternalLeaf(): Unit {
    let provider = W3TestProvider("oros-test", "id", UInt64.Max, { => W3BoundaryHandshakeEngine(TlsHandshakeStep.Complete) })
    provider.expectedSpki = Some([0x30u8, 0x05u8])
    let leafA = TlsCertificate([0x30u8, 0x0au8, 0x01u8])
    let leafB = TlsCertificate([0x30u8, 0x0au8, 0x02u8])
    let key1 = TlsPrivateKey.pkcs8([1u8, 2u8])
    let key2 = TlsPrivateKey.pkcs8([9u8, 8u8])
    try {
        let first = TlsLocalIdentity(TlsCertificateChain([leafA]), key1)
        let sameChain = TlsLocalIdentity(TlsCertificateChain([TlsCertificate([0x30u8, 0x0au8, 0x01u8])]), key2)
        let otherChain = TlsLocalIdentity(TlsCertificateChain([leafB]), key2)
        @Expect(first.contextIdentity, sameChain.contextIdentity)
        @Expect(first.contextIdentity != otherChain.contextIdentity)
    } finally {
        key1.close()
        key2.close()
    }
    let mismatched = TlsPrivateKey.external(provider, [0x30u8, 0x09u8],
        [TlsSignatureAlgorithm.EcdsaSecp256r1Sha256], W3NoopSigner())
    try {
        let error = @AssertThrows[TlsException](TlsLocalIdentity(TlsCertificateChain([leafA]), mismatched))
        @Expect(error.tlsCode, TlsErrorCode.PrivateKeyFailure)
    } finally { mismatched.close() }
}

@Test
func externalKeyKeepsOpaqueMetadataAndDistinctContextEpochs(): Unit {
    let provider = W3TestProvider("oros-test", "ext", UInt64.Max, { => W3BoundaryHandshakeEngine(TlsHandshakeStep.Complete) })
    let signer = W3NoopSigner()
    let spki: Array<Byte> = [0x30u8, 0x05u8, 0x01u8]
    let schemes = [TlsSignatureAlgorithm.EcdsaSecp256r1Sha256]
    let firstKey = TlsPrivateKey.external(provider, spki, schemes, signer)
    let secondKey = TlsPrivateKey.external(provider, spki, schemes, signer)
    spki[0] = 0u8
    try {
        let binding = firstKey.externalBinding().getOrThrow()
        @Expect(binding.subjectPublicKeyInfoDer(), [0x30u8, 0x05u8, 0x01u8])
        @Expect(binding.signatureAlgorithms(), [TlsSignatureAlgorithm.EcdsaSecp256r1Sha256])
        @Expect(!binding.hasDecryptor)
        let _ = @AssertThrows[IllegalStateException](firstKey.withPkcs8 { b => b.size })
        let chain = TlsCertificateChain([TlsCertificate([0x30u8, 0x03u8, 0x01u8])])
        let firstServer = TlsServerContext.builder(provider.capabilities())
            .identity(TlsLocalIdentity(chain, firstKey)).build()
        let secondServer = TlsServerContext.builder(provider.capabilities())
            .identity(TlsLocalIdentity(chain, secondKey)).build()
        @Expect(firstServer.contextVersion != secondServer.contextVersion)
        @Expect(!provider.capabilities().supports(TlsCapability.HardwareKeys))
    } finally {
        firstKey.close()
        secondKey.close()
    }
    @Expect(!signer.closed)
    let _ = @AssertThrows[IllegalStateException](firstKey.externalBinding())
}

@Test
func customTestProviderSatisfiesProductionProviderAndSessionContract(): Unit {
    let provider = W3TestProvider("oros-test", "test-one", UInt64.Max,
        { => W3BoundaryHandshakeEngine(TlsHandshakeStep.Complete) })
    try {
        @Expect(provider.manifest().providerId, "oros-test")
        @Expect(provider.manifest().fingerprint, "test-one")
        @Expect(provider.capabilities().supports(TlsCapability.Tls13))
        let context = w3ClientContext(provider)
        let engine = provider.createClientEngine(context, TlsReferenceIdentity.dns("example.com"))
        @Expect(match (engine.handshakeStep()) { case TlsHandshakeStep.Complete => true; case _ => false })
        engine.close()
        let transport = W3ChunkedTransport(Array<Byte>())
        let session = TlsSession.connect(provider, context, TlsReferenceIdentity.dns("example.com"),
            transport, transport, transport)
        session.close()
        @Expect(session.isClosed())
    } finally {
        provider.close()
    }
    @Expect(@AssertThrows[TlsException](provider.fillSecureRandom([0u8])).tlsCode, TlsErrorCode.Closed)
}
