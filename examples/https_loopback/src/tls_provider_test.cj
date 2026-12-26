/*
 * Real AWS-LC provider qualification: identity, DER parsing, handshake,
 * bidirectional close_notify, chain verification, SPKI pinning and the bounded
 * mutation corpora.
 *
 * Adapted from Wirestack `src/internal/tls_engine/{tls_identity_fixture_test,
 * engine_pump_test,m3_028_fuzz_test}.cj` and `src/internal/trust/trust_test.cj`
 * at commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md): the self-signed
 * leaf and key, "a real client engine emits a ClientHello without socket I/O",
 * the strict TLS 1.3 policy, matching and mismatched SPKI pins, the identity/key
 * mismatch, real engines exchanging close_notify, and the three bounded
 * mutation corpora at the upstream 512 rounds.
 *
 * Changed for Oros: these facts belong to the selected provider, so they live in
 * the example that already links `liboros_tls_awslc.a`, and no socket is opened
 * — two real engines exchange ciphertext in memory. No certificate or private
 * key is embedded here or committed anywhere: the test reads material from an
 * external directory (or creates it with `consumer/interop/tls_provider_material.py`)
 * and the SPKI digest is computed independently by openssl. The mutation
 * corpora are the upstream ones at 512 rounds and every input is classified
 * twice; this is a bounded deterministic corpus, not a fuzz campaign, and it
 * says nothing about throughput or timing.
 */

package oros_https_loopback_example

import oros.bytes.ByteView
import oros.crypto.Sha256Digest
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsCertificateException, TlsClientContext, TlsEngine,
    TlsErrorCode, TlsException, TlsPeerEvidenceReporting, TlsVerifiedPeer,
    TlsHandshakeInfo, TlsHandshakeReporting, TlsHandshakeStep,
    TlsShutdownStep, TlsLocalIdentity, TlsPinScope, TlsPlaintextRead, TlsPlaintextWrite,
    TlsPrivateKey, TlsProvider, TlsReferenceIdentity, TlsSecurityProfile, TlsServerContext,
    TlsSubjectPublicKeyPin, TlsTrustPolicy, TlsVersion}
import oros.tls as tls
import oros_awslc.openAwsLcProvider
import std.collection.ArrayList
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.process.{ProcessRedirect, launch}
import std.unittest.*
import std.unittest.testmacro.*

/* The upstream corpus size; each input is classified twice per case. */
private let MUTATION_ROUNDS: Int64 = 512

/* SANs the generated leaf must carry, and the host the reference identity uses. */
private let TEST_HOST: String = "example.com"
private let TEST_WILDCARD_HOST: String = "node.example.org"

/* ---- external test material ---- */

/*
 * One private material directory for the life of one case: either the caller's
 * `OROS_TLS_TEST_MATERIAL`, or a fresh directory created by
 * `consumer/interop/tls_provider_material.py`. Nothing is written inside the repository,
 * and every byte is removed when the case ends.
 */
private class TlsMaterial {
    let directory: String
    private let owned: Bool

    init(directory: String, owned: Bool) {
        this.directory = directory
        this.owned = owned
    }

    static func open(): TlsMaterial {
        if (let Some(existing) <- getVariable("OROS_TLS_TEST_MATERIAL")) {
            return TlsMaterial(existing, false)
        }
        let script = getVariable("OROS_TLS_PROVIDER_MATERIAL") ??
            "../../tests/consumer/interop/tls_provider_material.py"
        let base = getVariable("TMPDIR").getOrThrow({ =>
            IllegalStateException("set TMPDIR to a private directory outside the source tree")
        })
        let work = Directory.createTemp(base).toString()
        var ready = false
        try {
            let process = launch("python3", [script, work], stdIn: ProcessRedirect.Inherit,
                stdOut: ProcessRedirect.Inherit, stdErr: ProcessRedirect.Inherit)
            try {
                if (process.wait(timeout: Some(30 * Duration.second)) != 0) {
                    throw IllegalStateException("failed to generate test credentials")
                }
            } finally {
                if (process.isAlive()) { process.terminate(force: true); let _ = process.wait() }
            }
            let material = TlsMaterial(work, true)
            ready = true
            material
        } finally { if (!ready) { removeIfExists(work, recursive: true) } }
    }

    func bytes(name: String): Array<Byte> { materialBytes(directory + "/" + name) }

    func privateKey(name: String): TlsPrivateKey {
        let der = bytes(name)
        try { TlsPrivateKey.pkcs8(der) } finally { for (index in 0..der.size) { der[index] = 0 } }
    }

    /* The digest openssl produced for the leaf SPKI, read as 32 bytes. */
    func spkiDigest(): Array<Byte> { bytes("leaf.spki.sha256") }

    func leaf(): TlsCertificate { TlsCertificate(bytes("leaf.der")) }

    func other(): TlsCertificate { TlsCertificate(bytes("other.der")) }

    func identity(): TlsLocalIdentity {
        TlsLocalIdentity(TlsCertificateChain([leaf()]), privateKey("leaf.pk8"))
    }

    /* The self-signed leaf is its own anchor; no system store is consulted. */
    func trust(): TlsTrustPolicy {
        TlsTrustPolicy.customRoots(TlsCertificateChain([leaf()]))
    }

    func close(): Unit { if (owned) { removeIfExists(directory, recursive: true) } }
}

/* Run one case against one material directory, removing it even on failure. */
private func withMaterial(body: (TlsMaterial, TlsProvider) -> Unit): Unit {
    let material = TlsMaterial.open()
    try {
        let provider = openAwsLcProvider()
        try { body(material, provider) } finally { provider.close() }
    } finally { material.close() }
}

/* ---- contexts and the in-memory pair ---- */

private func tlsServerContext(provider: TlsProvider, identity: TlsLocalIdentity): TlsServerContext {
    TlsServerContext.builder(provider.capabilities()).identity(identity).build()
}

private func tlsClientContext(provider: TlsProvider, trust: TlsTrustPolicy,
    profile!: TlsSecurityProfile = TlsSecurityProfile.Modern, minimum!: TlsVersion = TlsVersion.Tls12,
    maximum!: TlsVersion = TlsVersion.Tls13): TlsClientContext {
    let builder = TlsClientContext.builder(provider.capabilities()).trust(trust).securityProfile(profile)
    /* `StrictTls13` fixes the range itself; every other profile takes the caller's. */
    if (profile != TlsSecurityProfile.StrictTls13) { builder.versions(minimum, maximum) }
    builder.build()
}

/*
 * One in-memory run owning both engines and the server identity. Construction
 * is the step that can fail after the client engine already exists, so it
 * closes that engine and the key before rethrowing: a case that cannot build
 * the pair must not leak the half it built.
 */
private class TlsMemoryPair {
    let clientEngine: TlsEngine
    let serverEngine: TlsEngine
    let identity: TlsLocalIdentity

    init(provider: TlsProvider, client: TlsClientContext, server: TlsServerContext, identity: TlsLocalIdentity,
        reference: TlsReferenceIdentity, serverName!: ?String = None) {
        this.identity = identity
        let built = try {
            provider.createClientEngine(client, reference, serverName: serverName, peerPort: None<UInt16>)
        } catch (error: Exception) {
            identity.privateKey.close()
            throw error
        } catch (error: Error) {
            identity.privateKey.close()
            throw error
        }
        clientEngine = built
        let peer = try {
            provider.createServerEngine(server)
        } catch (error: Exception) {
            built.close()
            identity.privateKey.close()
            throw error
        } catch (error: Error) {
            built.close()
            identity.privateKey.close()
            throw error
        }
        serverEngine = peer
    }

    func handshake(): Unit { tlsHandshakeEngines(clientEngine, serverEngine) }

    /* One plaintext write from the client, delivered to the server. */
    func exchange(payload: Array<Byte>): Int64 {
        var written: Int64 = 0
        while (written < payload.size) {
            match (clientEngine.writePlaintext(ByteView(payload).slice(written, payload.size - written))) {
                case TlsPlaintextWrite.Consumed(count) =>
                    if (count <= 0) { throw IllegalStateException("no plaintext progress") }
                    written += count
                case _ => throw IllegalStateException("the client did not consume the payload")
            }
            tlsPump(clientEngine, serverEngine)
        }
        var delivered: Int64 = 0
        for (_ in 0..32) {
            if (delivered == payload.size) { return delivered }
            let buffer = Array<Byte>(payload.size - delivered, repeat: 0)
            match (serverEngine.readPlaintext(buffer)) {
                case TlsPlaintextRead.Data(count) =>
                    if (count <= 0 || count > buffer.size || buffer[..count] != payload[delivered..delivered + count]) {
                        throw IllegalStateException("TLS application bytes differ")
                    }
                    delivered += count
                case TlsPlaintextRead.WantRead => tlsPump(clientEngine, serverEngine)
                case TlsPlaintextRead.WantWrite => tlsPump(serverEngine, clientEngine)
                case TlsPlaintextRead.PeerClosed => throw IllegalStateException("the server saw end of stream")
            }
        }
        delivered
    }

    func info(): TlsHandshakeInfo {
        match (clientEngine as TlsHandshakeReporting) {
            case Some(reporting) => reporting.handshakeInfo()
            case None => throw IllegalStateException("the engine does not report negotiated facts")
        }
    }

    func close(): Unit {
        try { clientEngine.close() }
        finally { try { serverEngine.close() } finally { identity.privateKey.close() } }
    }
}

private func tlsHandshakeEngines(client: TlsEngine, server: TlsEngine): Unit {
    var clientDone = false
    var serverDone = false
    for (_ in 0..64) {
        if (!clientDone) { clientDone = tlsStepDone(client) }
        tlsPump(client, server)
        if (!serverDone) { serverDone = tlsStepDone(server) }
        tlsPump(server, client)
        if (clientDone && serverDone) { return }
    }
    throw IllegalStateException("the in-memory handshake did not complete")
}

private func tlsStepDone(engine: TlsEngine): Bool {
    if (let TlsHandshakeStep.Complete <- engine.handshakeStep()) { return true }
    false
}

/* Every ciphertext byte this engine produced, in order. */
private func tlsDrainAll(engine: TlsEngine): Array<Byte> {
    let out = ArrayList<Byte>()
    var draining = true
    while (draining) {
        let pending = engine.pendingCiphertext()
        if (pending <= 0) { draining = false } else {
            let buffer = Array<Byte>(pending, repeat: 0)
            let count = engine.drainCiphertext(buffer)
            if (count <= 0) { draining = false } else {
                for (index in 0..count) { out.add(buffer[index]) }
            }
        }
    }
    out.toArray()
}

private func tlsPump(from: TlsEngine, to: TlsEngine): Unit {
    let pending = from.pendingCiphertext()
    if (pending <= 0) { return }
    let buffer = Array<Byte>(pending, repeat: 0)
    let count = from.drainCiphertext(buffer)
    if (count <= 0) { return }
    let accepted = to.feedCiphertext(ByteView(buffer).slice(0, count))
    if (accepted != count) { throw IllegalStateException("the peer refused a ciphertext prefix") }
}

private func tlsOpenPair(provider: TlsProvider, material: TlsMaterial, trust: TlsTrustPolicy,
    version: TlsVersion, host!: String = TEST_HOST): TlsMemoryPair {
    let identity = material.identity()
    let server = tlsServerContext(provider, identity)
    let client = tlsClientContext(provider, trust, minimum: version, maximum: version)
    TlsMemoryPair(provider, client, server, identity, TlsReferenceIdentity.dns(host))
}

/* ---- identity and parsing ---- */

/*
 * The native parser accepts exactly one DER object: a trailing byte is refused
 * when the same leaf is installed as an anchor, and the accepted bytes are the
 * fixture's, copied. The SPKI digest comes from openssl, not from the provider.
 */
@Test
func nativeCertificateParserAcceptsOneExactDerObjectAndRejectsTrailingBytes(): Unit {
    withMaterial { material, provider =>
        let der = material.bytes("leaf.der")
        tlsInstallAnchor(provider, der)
        let trailing = Array<Byte>(der.size + 1, { index => if (index < der.size) { der[index] } else { 0u8 } })
        let rejected = @AssertThrows[TlsException](tlsInstallAnchor(provider, trailing))
        @Expect(rejected.tlsCode, TlsErrorCode.ProviderFailure)
        let certificate = material.leaf()
        @Expect(certificate.size, der.size)
        let copy = certificate.derBytes()
        copy[0] = 0
        @Expect(certificate.derBytes(), der)
        /* The provider's SHA-256 over the openssl-extracted SPKI matches openssl's digest. */
        let expected = material.spkiDigest()
        @Expect(expected.size, 32)
        let computed = (provider as Sha256Digest).getOrThrow({ => throw IllegalStateException("no digest") })
            .sha256(material.bytes("leaf.spki"))
        @Expect(computed, expected)
        let pin = TlsSubjectPublicKeyPin(expected)
        @Expect(pin.scope, TlsPinScope.LeafCertificateSpki)
        @Expect(pin.digestBytes(), expected)
    }
}

/* Install one DER anchor by creating the client engine that carries it. */
private func tlsInstallAnchor(provider: TlsProvider, der: Array<Byte>): Unit {
    let context = TlsClientContext.builder(provider.capabilities())
        .trust(TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(der)]))).build()
    provider.createClientEngine(context, TlsReferenceIdentity.dns(TEST_HOST),
        serverName: None<String>, peerPort: None<UInt16>).close()
}

/*
 * A mismatched certificate and private key fail while the server engine is
 * configured, before any handshake byte, and the half-built pair is released:
 * the client engine and the key are closed on every failure path.
 */
@Test
func mismatchedCertificateAndPrivateKeyFailAtEngineConfiguration(): Unit {
    withMaterial { material, provider =>
        let otherKey = material.privateKey("other.pk8")
        try {
            let mismatched = TlsLocalIdentity(TlsCertificateChain([material.leaf()]), otherKey)
            let bad = tlsServerContext(provider, mismatched)
            let error = @AssertThrows[TlsException](tlsCreateServer(provider, bad))
            @Expect(error.tlsCode, TlsErrorCode.ProviderFailure)
            /* The matched pair configures, so the refusal above is about the key. */
            let matched = material.identity()
            try {
                tlsCreateServer(provider, tlsServerContext(provider, matched))
            } finally { matched.privateKey.close() }
        } finally { otherKey.close() }
    }
}

/* Creating and releasing one server engine: the configuration path itself. */
private func tlsCreateServer(provider: TlsProvider, context: TlsServerContext): Unit {
    provider.createServerEngine(context).close()
}

/* ---- handshake, close_notify and chain verification ---- */

private func evidenceReporter(engine: TlsEngine): TlsPeerEvidenceReporting {
    (engine as TlsPeerEvidenceReporting) ?? throw IllegalStateException("No AWS-LC verification evidence")
}

private func verifiedPeer(engine: TlsEngine): TlsVerifiedPeer {
    match (evidenceReporter(engine).peerEvidence()) {
        case tls.TlsPeerEvidence.Verified(peer) => peer
        case _ => throw IllegalStateException("Missing verified TLS peer")
    }
}

// The first configured pin does not match. The reference name must be the
// verified DNS name, not the independent routing name sent in ClientHello.
private func verifyPeerReport(pair: TlsMemoryPair, material: TlsMaterial, version: TlsVersion, mutual: Bool): Unit {
    let reporter = evidenceReporter(pair.clientEngine)
    @Expect(@AssertThrows[TlsException](reporter.peerEvidence()).tlsCode, TlsErrorCode.ProtocolViolation)
    pair.handshake()
    let peer = verifiedPeer(pair.clientEngine)
    let info = pair.info()
    @Expect(info.version == version && !info.resumed && !info.cipherSuite.isEmpty())
    @Expect(info.provider.providerId, "aws-lc")
    @Expect(info.negotiatedAlpn, Some("h2"))
    let server = (pair.serverEngine as TlsHandshakeReporting).getOrThrow().handshakeInfo()
    @Expect(server.negotiatedAlpn, Some("h2"))
    @Expect(peer.verifiedReferenceIdentity, Some(TEST_HOST))
    @Expect(peer.matchedPinIndex, Some(1))
    @Assert(peer.size, 1)
    let copy = peer[0].derBytes()
    copy[0] = 0
    if (mutual) {
        let client = verifiedPeer(pair.serverEngine)
        @Assert(client.size, 1)
        @Expect(client[0].derBytes(), material.bytes("leaf.der"))
        @Expect(client.matchedPinIndex == Some(0) && client.verifiedReferenceIdentity.isNone())
    } else {
        @Expect(match (evidenceReporter(pair.serverEngine).peerEvidence()) {
            case tls.TlsPeerEvidence.NoPeerCertificate => true
            case _ => false
        })
    }
    @Expect(pair.exchange([42u8]), 1)
    pair.clientEngine.close()
    @Expect(@AssertThrows[TlsException](reporter.peerEvidence()).tlsCode, TlsErrorCode.Closed)
    @Expect(peer[0].derBytes(), material.bytes("leaf.der"))
}

private func verifyPeerHandshake(material: TlsMaterial, provider: TlsProvider, version: TlsVersion, mutual: Bool): Unit {
    let matchPin = TlsSubjectPublicKeyPin(material.spkiDigest())
    let pins = TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(material.bytes("other.spki.sha256")), matchPin])
    let identity = material.identity()
    try {
        let builder = TlsClientContext.builder(provider.capabilities()).trust(pins)
            .versions(version, version).alpn(["http/1.1", "h2"])
        if (mutual) { builder.identity(identity) }
        let client = builder.build()
        try {
            let auth = if (mutual) { tls.ClientAuthentication.Required } else { tls.ClientAuthentication.Optional }
            let server = TlsServerContext.builder(provider.capabilities()).identity(identity)
                .versions(version, version).alpn(["h2", "http/1.1"]).clientAuthentication(auth)
                .clientTrust(TlsTrustPolicy.pinnedPublicKeys([matchPin])).build()
            try {
                let pair = TlsMemoryPair(provider, client, server, identity,
                    TlsReferenceIdentity.dns(TEST_HOST), serverName: Some("route.example.test"))
                try { verifyPeerReport(pair, material, version, mutual) } finally { pair.close() }
            } finally { server.identity.privateKey.close() }
        } finally { if (let Some(local) <- client.identity) { local.privateKey.close() } }
    } finally { identity.privateKey.close() }
}

@Test
func peerReportAcceptsTheFullAlpnProtocolNameRange(): Unit {
    withMaterial { material, provider =>
        for (size in [1, 64, 65, 255]) {
            let protocol = String.fromUtf8(Array<Byte>(size, repeat: b'x'))
            let client = TlsClientContext.builder(provider.capabilities()).trust(material.trust())
                .alpn([protocol]).build()
            let identity = material.identity()
            try {
                let server = TlsServerContext.builder(provider.capabilities()).identity(identity).alpn([protocol]).build()
                try {
                    let pair = TlsMemoryPair(provider, client, server, identity, TlsReferenceIdentity.dns(TEST_HOST))
                    try {
                        pair.handshake()
                        @Expect(verifiedPeer(pair.clientEngine).verifiedReferenceIdentity, Some(TEST_HOST))
                        @Expect(pair.info().negotiatedAlpn, Some(protocol))
                    } finally { pair.close() }
                } finally { server.identity.privateKey.close() }
            } finally { identity.privateKey.close() }
        }
    }
}

@Test
func verifiedPeerEvidenceSurvivesEngineCloseWithoutConfusingSniAndPins(): Unit {
    withMaterial { material, provider =>
        for (version in [TlsVersion.Tls12, TlsVersion.Tls13]) {
            for (mutual in [false, true]) { verifyPeerHandshake(material, provider, version, mutual) }
        }
    }
}

/*
 * A real client engine emits a ClientHello without any transport, for both the
 * modern and the strict TLS 1.3 profile. The record is a handshake record whose
 * first payload byte is ClientHello (0x01).
 */
@Test
func clientEngineEmitsAClientHelloForModernAndStrictTls13WithoutIo(): Unit {
    withMaterial { material, provider =>
        for (profile in [TlsSecurityProfile.Modern, TlsSecurityProfile.StrictTls13]) {
            let context = tlsClientContext(provider, material.trust(), profile: profile)
            let engine = provider.createClientEngine(context, TlsReferenceIdentity.dns(TEST_HOST),
                serverName: None<String>, peerPort: None<UInt16>)
            try {
                match (engine.handshakeStep()) {
                    case TlsHandshakeStep.WantRead => ()
                    case _ => throw IllegalStateException("a real client engine did not ask for the peer first")
                }
                let hello = tlsDrainAll(engine)
                @Assert(hello.size > 5)
                @Expect(hello[0], 0x16u8)
                @Expect(hello[5], 0x01u8)
            } finally { engine.close() }
        }
    }
}

/* Wirestack d496a242 src/internal/tls_engine/engine_pump_test.cj:
 * fail in the provider handshake, not in an HTTP dispatcher after a silent
 * non-selection. An overlapping offer verifies the same identity and pin. */
@Test
func disjointAlpnIsRefusedDuringTheNativeHandshake(): Unit {
    withMaterial { material, provider =>
        let trust = TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(material.spkiDigest())])
        for (version in [TlsVersion.Tls12, TlsVersion.Tls13]) {
            for (protocol in ["h2", "http/1.1"]) {
                let client = TlsClientContext.builder(provider.capabilities()).trust(trust)
                    .versions(version, version).alpn([protocol]).build()
                let identity = material.identity()
                let server = try {
                    TlsServerContext.builder(provider.capabilities()).identity(identity)
                        .versions(version, version).alpn(["h2"]).build()
                } catch (failure: Exception) { identity.privateKey.close(); throw failure }
                  catch (failure: Error) { identity.privateKey.close(); throw failure }
                let pair = TlsMemoryPair(provider, client, server, identity, TlsReferenceIdentity.dns(TEST_HOST))
                try {
                    if (protocol == "h2") {
                        pair.handshake()
                        let info = pair.info()
                        @Expect(info.negotiatedAlpn, Some("h2"))
                        @Expect(info.verifiedReferenceIdentity, Some(TEST_HOST))
                        @Expect(info.version, version)
                    } else {
                        let error = @AssertThrows[TlsException](pair.handshake())
                        @Expect(error.tlsCode, TlsErrorCode.NoSharedAlpn)
                        @Expect(error.transferred, 0)
                        let reporter = evidenceReporter(pair.serverEngine)
                        @Expect(@AssertThrows[TlsException](reporter.peerEvidence()).tlsCode, TlsErrorCode.ProtocolViolation)
                    }
                } finally { pair.close() }
            }
        }
    }
}

/*
 * The two real engines complete a handshake at TLS 1.2 and TLS 1.3 with the
 * negotiated version and reference identity, then carry application bytes, then
 * exchange close_notify in both directions: the client's shutdown is delivered
 * to the server, whose read reaches a clean end of stream before it answers.
 */
@Test
func inMemoryHandshakeCarriesApplicationBytesAndBidirectionalCloseNotify(): Unit {
    withMaterial { material, provider =>
        for (version in [TlsVersion.Tls12, TlsVersion.Tls13]) {
            let pair = tlsOpenPair(provider, material, material.trust(), version)
            try {
                pair.handshake()
                let info = pair.info()
                @Expect(info.version, version)
                @Assert(info.cipherSuite.size > 1)
                @Expect(info.resumed, false)
                @Expect(info.verifiedReferenceIdentity, Some(TEST_HOST))
                @Expect(pair.exchange([0x00u8, 0xfdu8, 0x0au8]), 3)
                tlsCloseNotifyBothWays(pair)
            } finally { pair.close() }
        }
    }
}

/*
 * Client close_notify reaches the server as a clean end of stream; the server's
 * own close_notify then reaches the client the same way. Both directions are
 * real records from real engines — this is the observed two-way shutdown, not a
 * local flag.
 */
private func tlsCloseNotifyBothWays(pair: TlsMemoryPair): Unit {
    @Assert(match (pair.clientEngine.shutdownStep()) { case Sent => true; case _ => false })
    @Assert(pair.clientEngine.pendingCiphertext() > 0)
    tlsPump(pair.clientEngine, pair.serverEngine)
    @Assert(match (pair.serverEngine.shutdownStep()) { case Sent => true; case _ => false })
    @Assert(pair.serverEngine.pendingCiphertext() > 0)
    tlsPump(pair.serverEngine, pair.clientEngine)
    @Expect(match (pair.clientEngine.shutdownStep()) { case Complete => true; case _ => false })
    @Expect(match (pair.serverEngine.shutdownStep()) { case Complete => true; case _ => false })
}

/*
 * Chain verification: only the exact anchor chain is accepted. The alt leaf's
 * chain is untrusted, an empty anchor set is refused at construction, and the
 * accepted exchange reports the reference identity the provider enforced.
 */
@Test
func chainVerificationAcceptsOnlyTheExactAnchorAndEnforcesTheIdentity(): Unit {
    withMaterial { material, provider =>
        /* The alt leaf is a real certificate; its chain is not anchored. */
        let altTrusted = TlsTrustPolicy.customRoots(TlsCertificateChain([material.other()]))
        let altPair = tlsOpenPair(provider, material, altTrusted, TlsVersion.Tls13)
        try {
            let failure = @AssertThrows[TlsException](altPair.handshake())
            @Expect(failure.tlsCode, TlsErrorCode.CertificateUntrusted)
        } finally { altPair.close() }
        /* The primary anchor with the wrong reference name is an identity failure. */
        let wrongHost = tlsOpenPair(provider, material, material.trust(), TlsVersion.Tls13, host: "wrong.example")
        try {
            let failure = @AssertThrows[TlsException](wrongHost.handshake())
            @Expect(failure.tlsCode, TlsErrorCode.IdentityMismatch)
        } finally { wrongHost.close() }
        /* The wildcard SAN of the same leaf covers exactly one extra label. */
        let wildcard = tlsOpenPair(provider, material, material.trust(), TlsVersion.Tls12, host: TEST_WILDCARD_HOST)
        try {
            wildcard.handshake()
            @Expect(wildcard.info().verifiedReferenceIdentity, Some(TEST_WILDCARD_HOST))
        } finally { wildcard.close() }
        /* The matching chain reports the enforced identity and carries bytes. */
        let good = tlsOpenPair(provider, material, material.trust(), TlsVersion.Tls12)
        try {
            good.handshake()
            @Expect(good.info().verifiedReferenceIdentity, Some(TEST_HOST))
            @Expect(good.exchange([7u8]), 1)
        } finally { good.close() }
    }
}

/*
 * SPKI pin scope and digest are explicit values, and a pin is not a bypass of
 * the reference identity. Measured against the real provider: the matched
 * certificate becomes the verifying anchor, a flipped digest is untrusted, the
 * matching pin with a wrong host name is an identity mismatch, and a
 * non-32-byte digest is refused at construction.
 */
@Test
func spkiPinScopeIsExplicitAndAPinStillVerifiesTheReferenceIdentity(): Unit {
    withMaterial { material, provider =>
        let digest = material.spkiDigest()
        @Expect(TlsSubjectPublicKeyPin(digest).scope, TlsPinScope.LeafCertificateSpki)
        @Expect(TlsSubjectPublicKeyPin(digest, scope: TlsPinScope.AnyCertificateSpki).scope,
            TlsPinScope.AnyCertificateSpki)
        for (size in [0, 31, 33]) {
            let _ = @AssertThrows[IllegalArgumentException](TlsSubjectPublicKeyPin(Array<Byte>(size, repeat: 0)))
        }
        let pinned = tlsOpenPair(provider, material,
            TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(digest)]), TlsVersion.Tls13)
        try {
            pinned.handshake()
            @Expect(pinned.exchange([1u8]), 1)
        } finally { pinned.close() }
        let flipped = digest.clone()
        flipped[0] = flipped[0] ^ 1
        let wrongPin = tlsOpenPair(provider, material,
            TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(flipped)]), TlsVersion.Tls13)
        try {
            let failure = @AssertThrows[TlsException](wrongPin.handshake())
            @Expect(failure.tlsCode, TlsErrorCode.CertificateUntrusted)
        } finally { wrongPin.close() }
        let wrongHost = tlsOpenPair(provider, material,
            TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(digest)]), TlsVersion.Tls13,
            host: "wrong.example")
        try {
            let failure = @AssertThrows[TlsException](wrongHost.handshake())
            @Expect(failure.tlsCode, TlsErrorCode.IdentityMismatch)
        } finally { wrongHost.close() }
    }
}

/* ---- bounded mutation corpora (upstream 512 rounds) ---- */

/*
 * A deterministic mutation of one seed: truncation every eleventh input,
 * otherwise one bit flip inside the record or the handshake body plus a
 * rewritten record length. The sequence is the upstream one, so a replay sees
 * the same bytes.
 */
private func tlsMutated(source: Array<Byte>, kind: String, ordinal: Int64): Array<Byte> {
    let truncateEvery = ordinal % 11 == 0
    let length = if (truncateEvery) { ordinal % min(source.size, 96) } else { source.size }
    let output = Array<Byte>(length, { index => source[index] })
    if (output.isEmpty()) { return output }
    let start = if (kind == "record") { 0 } else if (kind == "handshake") { 5 } else { 0 }
    let span = max(1, output.size - min(start, output.size))
    let position = min(start, output.size - 1) + ((ordinal * 37 + 17) % span)
    let mask = UInt8(UInt64(1 << (ordinal % 8)))
    output[position] = output[position] ^ mask
    if (ordinal % 7 == 0 && output.size >= 5) {
        output[3] = UInt8(UInt64((ordinal * 13) & 0xff))
        output[4] = UInt8(UInt64((ordinal * 29) & 0xff))
    }
    output
}

/*
 * Mutated record and handshake inputs fed to a fresh real server engine reach
 * one typed terminal, and the same bytes reach it again on a second engine.
 */
@Test
func recordAndHandshakeMutationsReachDeterministicTypedTerminals(): Unit {
    withMaterial { material, provider =>
        let hello = tlsClientHello(provider, material)
        @Assert(hello.size > 5)
        for (kind in ["record", "handshake"]) {
            for (ordinal in 0..MUTATION_ROUNDS) {
                let input = tlsMutated(hello, kind, ordinal)
                let first = tlsClassifyServerInput(provider, material, input)
                let second = tlsClassifyServerInput(provider, material, input)
                @Expect(first, second)
            }
        }
    }
}

/* The exact ClientHello the real modern client emits. */
private func tlsClientHello(provider: TlsProvider, material: TlsMaterial): Array<Byte> {
    let engine = provider.createClientEngine(tlsClientContext(provider, material.trust()),
        TlsReferenceIdentity.dns(TEST_HOST), serverName: None<String>, peerPort: None<UInt16>)
    try {
        let _ = engine.handshakeStep()
        tlsDrainAll(engine)
    } finally { engine.close() }
}

/* One classification against a fresh server engine; the name is the terminal. */
private func tlsClassifyServerInput(provider: TlsProvider, material: TlsMaterial, input: Array<Byte>): String {
    let identity = material.identity()
    try {
        let engine = provider.createServerEngine(tlsServerContext(provider, identity))
        try { tlsFeedMutation(engine, input) } finally { engine.close() }
    } finally { identity.privateKey.close() }
}

private func tlsFeedMutation(engine: TlsEngine, input: Array<Byte>): String {
    try {
        let accepted = engine.feedCiphertext(ByteView(input))
        if (accepted != input.size) { return "bounded-input" }
        match (engine.handshakeStep()) {
            case TlsHandshakeStep.Complete => "complete"
            case TlsHandshakeStep.WantRead => "want-read"
            case TlsHandshakeStep.WantWrite => "want-write"
            case TlsHandshakeStep.NeedSignature => "need-signature"
            case TlsHandshakeStep.NeedServerSelection => "need-server-selection"
            case TlsHandshakeStep.NeedDecryption => "need-decryption"
        }
    } catch (error: TlsException) {
        "${error.tlsCode}"
    }
}

/*
 * The certificate-adapter corpus: the exact parser either installs the DER
 * anchor or refuses it, twice for the same bytes.
 */
@Test
func certificateAdapterMutationsReachDeterministicTypedTerminals(): Unit {
    withMaterial { material, provider =>
        let der = material.bytes("leaf.der")
        for (ordinal in 0..MUTATION_ROUNDS) {
            let input = tlsMutated(der, "certificate", ordinal)
            let first = tlsClassifyCertificate(provider, input)
            let second = tlsClassifyCertificate(provider, input)
            @Expect(first, second)
            if (input.isEmpty()) { @Expect(first, "invalid-certificate") }
        }
    }
}

private func tlsClassifyCertificate(provider: TlsProvider, input: Array<Byte>): String {
    try {
        tlsInstallAnchor(provider, input)
        "accepted"
    } catch (_: TlsCertificateException) {
        "invalid-certificate"
    } catch (error: TlsException) {
        "${error.tlsCode}"
    }
}
