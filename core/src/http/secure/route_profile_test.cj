/*
 * Regression tests for prepared TLS client route profiles.
 *
 * The pinned upstream rule is Wirestack `client_rotation_test.cj`
 * (`nativeTlsAttemptRetainsSnapshotAndSecurityReplacementRejectsLateFactory`,
 * `rapidTlsUpdatesRetainOneContextAndDnsRotationDoesNotReopenClosedMaterial`) at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea: a settings replacement is
 * publishable only after its handshaker was created and released without a
 * connection, two updates with identical material still start a new TLS epoch,
 * and a failed update never leaves the previous generation's material readable.
 *
 * These cases use a scripted provider to isolate the transaction and the
 * credential lifecycle. A real AWS-LC engine refuses the same material; that is
 * covered by the driver, not by this file.
 */

package oros.http.secure

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.CancellationSource
@When[test]
import oros.http.{HttpAdaptiveSecuringAssembly, HttpAssemblyException, HttpCleartextAssembly, HttpConnectionAssembly,
    HttpClientSecurityRole, HttpDuplex, HttpOrigin, HttpPhysicalRetirementEvidence, HttpProtocolAcquisitionFailure,
    HttpRoute}
@When[test]
import oros.io.{DirectMemoryStream, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{TcpConnection, TcpDialer}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import oros.tls.{TlsCapabilities, TlsCertificate, TlsCertificateChain, TlsClientContext, TlsClientContextPreflight,
    TlsContextErrorCode, TlsContextException, TlsEngine, TlsErrorCode, TlsException, TlsExternalIdentityValidator,
    TlsExternalKey, TlsExternalSigner, TlsLocalIdentity, TlsPrivateKey, TlsProvider, TlsProviderManifest,
    TlsReferenceIdentity, TlsRuntimeSnapshot, TlsSecurityProfile, TlsServerContext,
    TlsSignatureAlgorithm, TlsSignatureRequest, TlsTrustPolicy}
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.AtomicInt64
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- offline validation and factory admission are distinct ---- */

@When[test]
private class ProfileProbeProvider <: TlsProvider & TlsExternalIdentityValidator & TlsClientContextPreflight {
    private let manifestValue = TlsProviderManifest("profile-probe", "1", "fingerprint", "probe", "0", 0x67fu64)
    let engines = AtomicInt64(0)
    let validations = AtomicInt64(0)
    var validatedKey: ?TlsPrivateKey = None
    let externalChecks = AtomicInt64(0)
    var refusal: ?TlsException = None
    var refuseEngine: ?TlsException = None

    public func manifest(): TlsProviderManifest { manifestValue }

    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: false)
    }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "probe", "probe", false, "none", Array<String>(), Array<String>(),
            Array<String>())
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        engines.fetchAdd(1)
        if (let Some(failure) <- refuseEngine) { throw failure }
        throw IllegalStateException("prepared profile fixture must not start an ordinary handshake")
    }

    public func validateClientContext(context: TlsClientContext): Unit {
        validations.fetchAdd(1)
        if (let Some(identity) <- context.identity) {
            @Expect(!identity.privateKey.isClosed())
            validatedKey = Some(identity.privateKey)
        }
        if (let Some(failure) <- refusal) { throw failure }
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        throw IllegalStateException("this fixture never accepts")
    }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    /* The provider-side association check. It parses no DER: these cases only
     * need the documented construction gate to run for a borrowed binding. */
    public func validateExternalIdentity(leaf: TlsCertificate, key: TlsExternalKey): Unit {
        externalChecks.fetchAdd(1)
    }

    public func close(): Unit { () }
}


@When[test]
private class RefusingDialer <: TcpDialer {
    private let clockValue: Clock = ProfileProbeClock()
    let connects = AtomicInt64(0)

    public prop clock: Clock { get() { clockValue } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connects.fetchAdd(1)
        throw IllegalStateException("a prepared profile must not dial")
    }
}

@When[test]
private class ProfileProbeClock <: Clock {
    private var current: MonotonicInstant = SystemClock().now()

    public func now(): MonotonicInstant { current }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("this clock installs no alarms")
    }
}

/* Counts borrowed-service use only: preparation must never sign or decrypt. */
@When[test]
private class ProbeSigner <: TlsExternalSigner {
    let calls = AtomicInt64(0)

    public func sign(request: TlsSignatureRequest, options: IOOptions): Array<Byte> {
        calls.fetchAdd(1)
        Array<Byte>()
    }
}

@When[test]
private func probeTrust(): TlsTrustPolicy {
    TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
}

@When[test]
private func probeChain(): TlsCertificateChain {
    TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))])
}

@When[test]
private func probeIdentity(key: TlsPrivateKey): TlsLocalIdentity {
    TlsLocalIdentity(probeChain(), key)
}

/* ---- an offline validation and a fresh epoch for every preparation ---- */

@When[test]
@Test
func preparedEpochsRequireOfflineValidationAndNeverOpenOrdinaryEngines(): Unit {
    let provider = ProfileProbeProvider()
    let first = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    @Expect(provider.validations.load() == 1 && provider.engines.load() == 0)
    /* Identical material, a new update: the epoch must differ, so a resumable
     * ticket from the previous profile cannot be offered to it. */
    let second = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    if (first.contextVersion == second.contextVersion) {
        throw IllegalStateException("two profiles with identical material shared one TLS epoch")
    }
    @Expect(provider.validations.load() == 2 && provider.engines.load() == 0)
    /* The policy is an explicit prepared setting, not a hidden constant: a
     * strict profile reports the policy it will enforce. */
    let strict = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(),
        policy: TlsSecurityProfile.StrictTls13)
    if (strict.securityProfile != TlsSecurityProfile.StrictTls13 ||
        first.securityProfile != TlsSecurityProfile.Modern) {
        throw IllegalStateException("the prepared security policy was not retained")
    }
    /* The provider's own refusal identity is never replaced. */
    let refusing = ProfileProbeProvider()
    refusing.refusal = Some(TlsException(TlsErrorCode.PrivateKeyFailure, "probe refused the key"))
    let invalid = refusedPreparation({ => HttpTlsRouteProfile.prepareHttp2(refusing, probeTrust()) })
    if (invalid.tlsCode != TlsErrorCode.PrivateKeyFailure || refusing.engines.load() != 0) {
        throw IllegalStateException("an invalid credential was republished or its failure replaced")
    }
    /* A provider that rejects the context it was handed (the real provider's
     * `ProviderMismatch` rule) is not retried and not republished. */
    let stranger = ProfileProbeProvider()
    stranger.refusal = Some(TlsException(TlsErrorCode.ProviderMismatch, "probe is not the context owner"))
    let mismatch = refusedPreparation({ => HttpTlsRouteProfile.prepareHttp11(stranger, probeTrust()) })
    if (mismatch.tlsCode != TlsErrorCode.ProviderMismatch || stranger.engines.load() != 0) {
        throw IllegalStateException("a provider mismatch was replaced or retried")
    }
    /* A trust policy the provider declares no capability for fails while the
     * context is being built: before any engine, so nothing can be published. */
    let untrusted = ProfileProbeProvider()
    let unsupported = try {
        let _ = HttpTlsRouteProfile.prepareAdaptive(untrusted, TlsTrustPolicy.system())
        false
    } catch (error: TlsContextException) {
        error.code == TlsContextErrorCode.UnsupportedCapability
    }
    if (!unsupported || untrusted.engines.load() != 0 || untrusted.validations.load() != 0) {
        throw IllegalStateException("a refused trust policy reached the provider")
    }
}

@When[test]
private func refusedPreparation(action: () -> HttpTlsRouteProfile): TlsException {
    try {
        let _ = action()
        throw IllegalStateException("an invalid route profile was published")
    } catch (error: TlsException) {
        error
    }
}

/* ---- failed preparation clears only its own copied credential ---- */

@When[test]
@Test
func failedPreparationClearsOnlyTheCopyItCreated(): Unit {
    let provider = ProfileProbeProvider()
    let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
    let identity = probeIdentity(source)
    let failure = TlsException(TlsErrorCode.PrivateKeyFailure, "probe refused native configuration")
    provider.refusal = Some(failure)
    try {
        let raised = refusedPreparation({ =>
            HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(), identity: identity)
        })
        @Expect(refEq(raised, failure))
        let copied = provider.validatedKey.getOrThrow()
        @Expect(!refEq(source, copied))
        @Expect(copied.isClosed() && !source.isClosed())
        @Expect(provider.validations.load() == 1 && provider.engines.load() == 0)
        provider.refusal = None
        let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(), identity: identity)
        @Expect(profile.retire())
        @Expect(!source.isClosed())
    } finally { source.close() }
}

/* ---- retirement is explicit and waits for the last pinned lease ---- */

@When[test]
@Test
func retireWaitsForTheLastPinnedLeaseAndReleasesTheCopy(): Unit {
    let provider = ProfileProbeProvider()
    let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
    let identity = probeIdentity(source)
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(), identity: identity)
    /* The profile copied the key; the caller's copy is still theirs. */
    let first = profile.pin()
    let second = profile.pin()
    let dialer = RefusingDialer()
    let assembly: HttpAdaptiveSecuringAssembly = profile.adaptiveAssembly(first)
    let route = HttpRoute(HttpCleartextAssembly(dialer), adaptive: Some(assembly))
    if (route.clock.now() != dialer.clock.now()) {
        throw IllegalStateException("the published adaptive assembly is not keyed on the caller's clock")
    }
    /* A sealed profile is not usable by a new generation and its copy is not
     * cleared while a pinned assembly is still live. */
    if (profile.retire()) { throw IllegalStateException("retire cleared a key a live lease still pins") }
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the copied credential was cleared before the last lease")
    }
    let repin = try { let _ = profile.pin(); false } catch (_: IllegalStateException) { true }
    if (!repin) { throw IllegalStateException("a retired profile accepted a new generation") }
    /* The last release performs exactly the pending clear; a second release or a
     * second retire changes nothing. */
    first.release()
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the copy went before the last lease returned")
    }
    second.release()
    second.release()
    if (!profile.preparedCredentialClosedForTest() || !profile.retire()) {
        throw IllegalStateException("the last lease did not clear the copied credential")
    }
    if (source.isClosed()) { throw IllegalStateException("retirement closed the caller's source key") }
    if (provider.engines.load() != 0 || provider.validations.load() != 1) {
        throw IllegalStateException("retirement touched the provider engine ledger")
    }
    /* A released lease can no longer publish an assembly. */
    let republish = try {
        let _ = profile.http11Assembly(second, dialer)
        false
    } catch (_: IllegalStateException) { true }
    if (!republish) { throw IllegalStateException("a released lease published an assembly") }
}

/* ---- borrowed external services are never withdrawn ---- */

@When[test]
@Test
func externalCredentialIsBorrowedNotOwned(): Unit {
    let provider = ProfileProbeProvider()
    let signer = ProbeSigner()
    let key = TlsPrivateKey.external(provider, [1u8], [TlsSignatureAlgorithm.EcdsaSecp256r1Sha256], signer)
    let identity = probeIdentity(key)
    let profile = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(), identity: identity)
    let lease = profile.pin()
    let _ = profile.retire()
    lease.release()
    if (!profile.isRetired) { throw IllegalStateException("the retired profile still holds its context") }
    /* The caller's binding survived: the signer was never invoked by
     * preparation and the caller's key is still usable for a new generation. */
    if (signer.calls.load() != 0) { throw IllegalStateException("preparation invoked the signer") }
    if (key.isClosed()) { throw IllegalStateException("retirement closed the borrowed external key") }
    let next = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(), identity: identity)
    let nextLease = next.pin()
    let _ = next.http2Assembly(nextLease, RefusingDialer())
    nextLease.release()
}

/* ---- an already-issued assembly cannot outlive its generation ---- */

@When[test]
private class CountingDialer <: TcpDialer {
    private let clockValue: Clock = ProfileProbeClock()
    let connects = AtomicInt64(0)

    public prop clock: Clock { get() { clockValue } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connects.fetchAdd(1)
        throw IllegalStateException("this fixture never dials")
    }
}

@When[test]
@Test
func issuedAssemblyRefusesAfterReleaseBeforeAnyDialOrEngine(): Unit {
    let provider = ProfileProbeProvider()
    let dialer = CountingDialer()
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    let lease = profile.pin()
    let assembly = profile.http11Assembly(lease, dialer)
    let enginesBefore = provider.engines.load()
    /* Released, then retired: the generation is gone, but the assembly value
     * this owner already holds is still reachable. */
    lease.release()
    let _ = profile.retire()
    let refused = try {
        let _ = assembly.assemble(HttpOrigin.parse("https://192.0.2.44/"))
        false
    } catch (_: IllegalStateException) { true }
    if (!refused) { throw IllegalStateException("a released generation still started a connection") }
    if (dialer.connects.load() != 0) { throw IllegalStateException("a released assembly dialed") }
    if (provider.engines.load() != enginesBefore) {
        throw IllegalStateException("a released assembly asked the provider for an engine")
    }
    /* The same holds for the strict and adaptive forms: neither reaches the
     * provider after release. */
    let strictProfile = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust())
    let strictLease = strictProfile.pin()
    let connector = strictProfile.http2Assembly(strictLease, dialer)
    strictLease.release()
    let strictRefused = try {
        let _ = connector.assemble(HttpOrigin.parse("https://192.0.2.44/"))
        false
    } catch (_: IllegalStateException) { true }
    if (!strictRefused || dialer.connects.load() != 0) {
        throw IllegalStateException("a released h2 assembly acquired a wire")
    }
}

/* ---- pin allocation order and refusal identity ---- */

@When[test]
@Test
func aFailedPinLeavesNoCountedLeaseBehind(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    lease.release()
    /* The last pin returning closes admission. A refused pin must not have
     * counted: retire() must then clear the copy immediately. */
    let refused = try { let _ = profile.pin(); false } catch (_: IllegalStateException) { true }
    if (!refused) { throw IllegalStateException("a closed generation accepted a new pin") }
    if (!profile.retire()) {
        throw IllegalStateException("a refused pin left a counted lease behind")
    }
    if (!profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the credential survived a completed retirement")
    }
    /* A second pin on the retired profile keeps the same refusal identity. */
    let again = try { let _ = profile.pin(); false } catch (_: IllegalStateException) { true }
    if (!again) { throw IllegalStateException("a retired profile accepted a pin") }
}

@When[test]
@Test
func abandoningAnUnpublishedTlsReservationDoesNotSealABorrowedProfile(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let candidate = profile.reserveLease()
    let _ = @AssertThrows[IllegalStateException](profile.adaptiveAssembly(candidate))
    candidate.release()
    candidate.release()
    @Expect(candidate.isReleased && !profile.preparedCredentialClosedForTest())
    let successor = profile.reserveLease()
    profile.commitLease(successor)
    let _ = profile.adaptiveAssembly(successor)
    successor.release()
    @Expect(profile.isRetired && profile.preparedCredentialClosedForTest())
}

@When[test]
@Test
func explicitProfileRetirementDefeatsAnUnpublishedReservationWithoutClearingItsSnapshotEarly(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let candidate = profile.reserveLease()
    @Expect(!profile.retire() && !profile.preparedCredentialClosedForTest())
    let _ = @AssertThrows[IllegalStateException](profile.commitLease(candidate))
    @Expect(!candidate.isReleased && !profile.isRetired)
    candidate.release()
    @Expect(profile.isRetired && profile.preparedCredentialClosedForTest())
}

/* ---- a live claimant keeps the credential readable ---- */

@When[test]
@Test
func retirementWaitsForAClaimantThatIsStillUsingTheGeneration(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    let use = profile.openUse(lease)
    lease.release()
    /* The last lease returned, so admission is closed; the claimant still holds
     * the generation, so the copy must stay readable. */
    if (profile.retire()) { throw IllegalStateException("retire cleared a live claimant's credential") }
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the copy went while a claimant was running")
    }
    /* A new attempt is refused now, while the claimant continues. */
    let refused = try { let _ = profile.openUse(lease); false } catch (_: IllegalStateException) { true }
    if (!refused) { throw IllegalStateException("a sealed generation admitted a new attempt") }
    use.complete()
    if (!profile.retire()) { throw IllegalStateException("the last claimant did not finish retirement") }
    if (!profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the credential survived its last claimant")
    }
}

/* ---- the counted use follows the wrapped terminal's real receipt ---- */

@When[test]
private class RefusingAbortTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    private let clockValue: Clock
    let aborts = AtomicInt64(0)
    var refuseAbort = true

    init(clockValue!: Clock = ProfileProbeClock()) { this.clockValue = clockValue }

    public prop clock: Clock { get() { clockValue } }
    public func close(options!: IOOptions = IOOptions()): Unit { () }
    public func abort(): Unit {
        aborts.fetchAdd(1)
        if (refuseAbort) { throw IllegalStateException("injected raw stop refusal") }
    }
    public func isClosed(): Bool { proof }
    /* Independent of the stop call: the endpoint may really have retired even
     * though its own stop raised. */
    var proof = false
    public func physicalRetirementConfirmed(): Bool { proof }
}

@When[test]
private class ReceiptTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    private let clockValue: Clock
    let closes = AtomicInt64(0)
    let aborts = AtomicInt64(0)
    var confirmed = false

    init(clockValue!: Clock = ProfileProbeClock()) { this.clockValue = clockValue }

    public prop clock: Clock { get() { clockValue } }
    public func close(options!: IOOptions = IOOptions()): Unit { closes.fetchAdd(1) }
    public func abort(): Unit { aborts.fetchAdd(1) }
    public func isClosed(): Bool { confirmed }
    public func physicalRetirementConfirmed(): Bool { confirmed }
}

@When[test]
@Test
func theCountedUseIsReturnedOnlyByARealPhysicalReceipt(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    /* Admitted while the generation is live, exactly as a pool attempt would. */
    let use = profile.openUse(lease)
    lease.release()
    let terminal = ReceiptTerminal()
    let wrapper = HttpTlsAdmittedResource(use, terminal, None)
    /* An observational close that did not really retire anything must not
     * return the charge. */
    wrapper.close(options: IOOptions())
    if (terminal.closes.load() != 1) { throw IllegalStateException("the wrapped close did not run") }
    if (profile.retire()) { throw IllegalStateException("an unconfirmed close released the generation") }
    /* The real retirement fact returns it exactly once. */
    terminal.confirmed = true
    wrapper.close(options: IOOptions())
    if (!profile.retire() || !profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the confirmed terminal did not settle the generation")
    }
    /* A second terminal call changes nothing. */
    let settled = profile.retire()
    if (!settled) { throw IllegalStateException("retirement became unproven after a repeated close") }
}

@When[test]
@Test
func failedTlsGenerationRetirementRetainsEveryExactWireOwner(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust())
    let lease = profile.pin()
    let assembly = profile.adaptiveAssembly(lease)
    let memory = DirectMemoryStream()
    let origin = HttpOrigin.parse("https://192.0.2.44/")
    let refused = TlsException(TlsErrorCode.IdentityMismatch, "injected native refusal")
    provider.refuseEngine = Some(refused)
    let terminals = Array<ReceiptTerminal>(65, { _ => ReceiptTerminal(clockValue: memory.clock) })
    for (terminal in terminals) {
        let wire = HttpDuplex(memory, memory, terminal)
        let result = @AssertThrows[TlsException](assembly.authenticateAdaptive(origin, wire, { check => check() },
            IOOptions()))
        @Assert(refEq(result, refused))
        @Assert(terminal.aborts.load(), 1)
    }
    lease.release()
    @Assert(!profile.retire())
    @Assert(profile.unsettledUses(), terminals.size)
    for (terminal in terminals) {
        @Assert(terminal.aborts.load(), 2)
        terminal.confirmed = true
    }
    @Assert(profile.retire())
    @Assert(profile.unsettledUses(), 0)
    @Assert(profile.retire())
    for (terminal in terminals) { @Assert(terminal.aborts.load(), 3) }
}

@When[test]
private class ProfileRawAssembly <: HttpConnectionAssembly {
    private let raw: HttpDuplex

    init(raw: HttpDuplex) { this.raw = raw }
    public prop clock: Clock { get() { raw.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex { raw }
}

@When[test]
@Test
func standaloneAdaptiveRetirementRetriesTheOriginalRawOwnerAfterFailure(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust())
    let lease = profile.pin()
    let memory = DirectMemoryStream()
    let terminal = ReceiptTerminal(clockValue: memory.clock)
    let wire = HttpDuplex(memory, memory, terminal)
    let refusal = TlsException(TlsErrorCode.IdentityMismatch, "injected native refusal")
    provider.refuseEngine = Some(refusal)
    let route = HttpRoute(ProfileRawAssembly(wire), adaptive: Some(profile.adaptiveAssembly(lease)))
    let fault = @AssertThrows[HttpProtocolAcquisitionFailure](route.selectProtocol("https://192.0.2.44/"))
    @Expect(refEq(fault.primary, refusal))
    fault.checkSecurityRetirement()
    @Expect(terminal.aborts.load(), 1)
    lease.release()
    @Expect(!profile.retire())
    @Expect(terminal.aborts.load(), 2)
    terminal.confirmed = true
    @Expect(profile.retire())
    @Expect(terminal.aborts.load(), 3)
}

@When[test]
@Test
func registrationStopAfterBudgetValidationPreventsNativeCreation(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust())
    let lease = profile.pin()
    let assembly = profile.adaptiveAssembly(lease)
    let memory = DirectMemoryStream()
    let terminal = ReceiptTerminal(clockValue: memory.clock)
    terminal.confirmed = true
    let wire = HttpDuplex(memory, memory, terminal)
    let stop = CancellationSource()
    let engines = provider.engines.load()
    provider.refuseEngine = Some(TlsException(TlsErrorCode.IdentityMismatch, "native creation must not run"))
    let failure = @AssertThrows[IOException](assembly.authenticateAdaptive(HttpOrigin.parse("https://192.0.2.44/"),
        wire, { check => check(); stop.cancel() }, IOOptions(token: stop.token)))
    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
    @Expect(provider.engines.load(), engines)
    @Expect(terminal.aborts.load(), 1)
    lease.release()
    @Expect(profile.retire())
}

/* ---- A: admission is bound to the issuing lease, not to the profile seal ---- */

@When[test]
@Test
func twoOutstandingLeasesKeepTheirOwnAdmission(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    let released = profile.pin()
    let surviving = profile.pin()
    let dialer = CountingDialer()
    let refusedAssembly = profile.http11Assembly(released, dialer)
    let liveAssembly = profile.http11Assembly(surviving, dialer)
    /* Only one lease returns; the profile stays open for the other. */
    released.release()
    let enginesBefore = provider.engines.load()
    /* An assembly issued under the released lease must not resolve or dial even
     * though a sibling lease still admits work on the same profile. */
    let refused = try {
        let _ = refusedAssembly.assemble(HttpOrigin.parse("https://192.0.2.44/"))
        false
    } catch (_: IllegalStateException) { true }
    if (!refused) { throw IllegalStateException("an assembly outlived the lease that issued it") }
    if (dialer.connects.load() != 0) { throw IllegalStateException("a stale-lease assembly dialed") }
    if (provider.engines.load() != enginesBefore) {
        throw IllegalStateException("a stale-lease assembly asked for an engine")
    }
    /* The sibling lease's assembly is still admitted: the refusal was per lease. */
    let liveRefused = try {
        let _ = liveAssembly.assemble(HttpOrigin.parse("https://192.0.2.44/"))
        false
    } catch (_: IllegalStateException) { false }
    /* It dials (and this fixture's dialer refuses), which proves it passed
     * admission rather than being stopped by the profile-wide state. */
    if (dialer.connects.load() != 1) {
        throw IllegalStateException("the surviving lease was refused admission")
    }
    surviving.release()
}

/* ---- B: one cleanup rule for retire, lease return and use return ---- */

@When[test]
@Test
func explicitRetireWithALiveLeaseAndUseClearsOnlyAfterBoth(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    let use = profile.openUse(lease)
    /* Seal while both counts are live. */
    if (profile.retire()) { throw IllegalStateException("retire cleared with a live lease and use") }
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the copy went early")
    }
    /* The use returning alone is not enough: the lease still holds. */
    use.complete()
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("a returning use cleared while a lease was live")
    }
    if (profile.retire()) { throw IllegalStateException("retire cleared while a lease was live") }
    /* Only the last lease performs the clear. */
    lease.release()
    if (!profile.preparedCredentialClosedForTest() || !profile.isRetired) {
        throw IllegalStateException("the last lease did not clear the copy")
    }
    if (!profile.retire()) { throw IllegalStateException("a settled retirement became unproven") }
}

/* ---- C': a failed opening settles only on the receipt's proof ---- */

@When[test]
@Test
func anOpeningFailureSettlesOnTheReceiptRatherThanBeingChargedForever(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    let dialer = CountingDialer()
    let assembly = profile.http11Assembly(lease, dialer)
    /* A cleartext origin is refused before the dial: no wire, nothing to prove. */
    let refused = try {
        let _ = assembly.assemble(HttpOrigin.parse("http://192.0.2.44/"))
        false
    } catch (_: HttpAssemblyException) { true }
    if (!refused || dialer.connects.load() != 0) {
        throw IllegalStateException("a cleartext origin reached acquisition")
    }
    /* A dial failure never created a wire either, and the receipt it would have
     * used was never begun: the generation is settled, not charged forever. */
    let dialFailed = try {
        let _ = assembly.assemble(HttpOrigin.parse("https://192.0.2.44/"))
        false
    } catch (error: IllegalStateException) {
        if (error.message.isEmpty()) { throw IllegalStateException("the primary failure was replaced") }
        true
    }
    if (!dialFailed || dialer.connects.load() != 1) {
        throw IllegalStateException("the dial failure did not reach the dialer")
    }
    if (provider.engines.load() != 0) {
        throw IllegalStateException("a failed opening created an engine")
    }
    lease.release()
    if (!profile.retire()) {
        throw IllegalStateException("a proven-clean opening failure left the generation charged")
    }
    if (!profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the settled generation did not clear its copy")
    }
}

/* ---- C'': the handoff guard keeps a live session charged until proof ---- */

@When[test]
private class HandoffProbeReader <: DirectReader {
    private let clockValue: Clock = ProfileProbeClock()
    public prop clock: Clock { get() { clockValue } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 { 0 }
}

@When[test]
private class HandoffProbeWriter <: DirectWriter {
    private let clockValue: Clock = ProfileProbeClock()
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Int64 { source.size }
}

@When[test]
@Test
func handoffGuardsTheLiveSessionInEveryMode(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    /* Mode 1: a terminal that cannot prove retirement keeps the use charged,
     * so the live session is never refunded on an observational close. */
    let unprovenUse = profile.openUse(lease)
    let unproven = ReceiptTerminal()
    let unprovenWire = handOffAdmission(unprovenUse, None,
        HttpDuplex(HandoffProbeReader(), HandoffProbeWriter(), unproven))
    unprovenWire.resource.close(options: IOOptions())
    if (unproven.aborts.load() + unproven.closes.load() == 0) {
        throw IllegalStateException("the guard did not stop the live terminal")
    }
    lease.release()
    if (profile.retire()) {
        throw IllegalStateException("an unproven handoff refunded a live session")
    }
    /* Mode 2: the same shape with a real receipt settles once the terminal
     * confirms, so a successful handoff is not permanently charged. */
    let second = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let secondLease = second.pin()
    let provenUse = second.openUse(secondLease)
    let proven = ReceiptTerminal()
    let provenWire = handOffAdmission(provenUse, None,
        HttpDuplex(HandoffProbeReader(), HandoffProbeWriter(), proven))
    proven.confirmed = true
    provenWire.resource.close(options: IOOptions())
    secondLease.release()
    if (!second.retire()) {
        throw IllegalStateException("a proven handoff left the generation charged")
    }
}

@When[test]
@Test
func theLateTunnelClaimKeepsTheExactRawOwnerUntilItConfirmsStop(): Unit {
    for (role in ["h1", "h2", "adaptive"]) {
        let provider = ProfileProbeProvider()
        let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
        let profile = prepareLeaseProbe(role, provider, probeIdentity(source))
        let lease = profile.pin()
        let terminal = ReceiptTerminal()
        let wire = HttpDuplex(HandoffProbeReader(), HandoffProbeWriter(), terminal)
        let origin = HttpOrigin.parse("https://192.0.2.44/")
        let seal = { nativeRetired: () -> Unit => lease.release(); nativeRetired() }
        try {
            let _ = @AssertThrows[IllegalStateException](openLeaseProbe(role, profile, lease, origin, wire, seal))
            @Expect(provider.engines.load() == 0 && provider.validations.load() == 1)
            @Expect(terminal.aborts.load() == 1 && !profile.preparedCredentialClosedForTest())
            terminal.confirmed = true
            @Expect(profile.retire() && terminal.aborts.load() == 2 && profile.preparedCredentialClosedForTest())
        } finally {
            lease.release()
            source.close()
        }
    }
}

@When[test]
private func prepareLeaseProbe(role: String, provider: TlsProvider, identity: TlsLocalIdentity): HttpTlsRouteProfile {
    match (role) {
        case "h1" => HttpTlsRouteProfile.prepareHttp11(provider, probeTrust(), identity: Some(identity))
        case "h2" => HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(), identity: Some(identity))
        case _ => HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(), identity: Some(identity))
    }
}

@When[test]
private func openLeaseProbe(role: String, profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease,
    origin: HttpOrigin, wire: HttpDuplex, seal: (() -> Unit) -> Unit): Unit {
    match (role) {
        case "h1" =>
            let _ = profile.http11Assembly(lease, RefusingDialer()).authenticateTunnel(origin, wire, seal, IOOptions())
        case "h2" =>
            let _ = profile.http2Assembly(lease, RefusingDialer()).authenticateTunnel(origin, wire, seal, IOOptions())
        case _ =>
            let _ = profile.adaptiveAssembly(lease).authenticateAdaptive(origin, wire, seal, IOOptions())
    }
}

/* ---- D: neither returned direction can reach the uncounted terminal ---- */

@When[test]
@Test
func returnedDirectionsCannotReachTheOriginalTerminal(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let lease = profile.pin()
    let use = profile.openUse(lease)
    let terminal = ReceiptTerminal()
    let duplex = admittedDuplex(use, None, HttpDuplex(HttpTlsTestReader(), HttpTlsTestWriter(), terminal))
    let readerCast = (duplex.reader as DirectResource)
    let writerCast = (duplex.writer as DirectResource)
    if (readerCast.isSome() || writerCast.isSome()) {
        throw IllegalStateException("a returned direction can be cast to the terminal")
    }
    /* The real terminal still settles the counted use exactly once. */
    terminal.confirmed = true
    duplex.resource.close(options: IOOptions())
    lease.release()
    if (!profile.retire()) { throw IllegalStateException("the counted use was not returned") }
}

@When[test]
private class HttpTlsTestReader <: DirectReader {
    private let clockValue: Clock = ProfileProbeClock()
    public prop clock: Clock { get() { clockValue } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 { 0 }
}

@When[test]
private class HttpTlsTestWriter <: DirectWriter {
    private let clockValue: Clock = ProfileProbeClock()
    public prop clock: Clock { get() { clockValue } }
    public func write(source: ByteView, options!: IOOptions): Int64 { source.size }
}

/* ---- the three role assemblies are the publication seam ---- */

@When[test]
@Test
func preparedProfilePublishesRoleAssembliesWithoutDialing(): Unit {
    let provider = ProfileProbeProvider()
    let dialer = RefusingDialer()
    let secure = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    let strict = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust())
    let adaptive = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust())
    let secureLease = secure.pin()
    let strictLease = strict.pin()
    let adaptiveLease = adaptive.pin()
    let one = HttpRoute(HttpCleartextAssembly(dialer), secure: Some(secure.http11Assembly(secureLease, dialer)),
        secureHttp2: Some(strict.http2Assembly(strictLease, dialer)),
        adaptive: Some(adaptive.adaptiveAssembly(adaptiveLease)))
    /* A prepared role cannot be published as a different role: the assemblies
     * own that rule, and this factory adds no second copy of it. */
    let refused = try {
        let _ = HttpRoute(HttpCleartextAssembly(dialer), secureHttp2: Some(secure.http2Assembly(secureLease, dialer)))
        false
    } catch (_: IllegalArgumentException) { true }
    if (!refused) { throw IllegalStateException("an HTTP/1.1 profile was published as strict h2") }
    /* A lease pins only the profile that issued it. */
    let crossed = try {
        let _ = strict.http11Assembly(secureLease, dialer)
        false
    } catch (_: IllegalStateException) { true }
    if (!crossed) { throw IllegalStateException("a lease published a different profile") }
    if (dialer.connects.load() != 0) { throw IllegalStateException("a published assembly dialed") }
    if (provider.engines.load() != 0 || provider.validations.load() != 3) {
        throw IllegalStateException("assembly construction changed the provider engine ledger")
    }
    if (one.clock.now() != dialer.clock.now()) {
        throw IllegalStateException("the published route is not keyed on the caller's clock")
    }
    secureLease.release()
    strictLease.release()
    adaptiveLease.release()
}

/* ---- prepared publication candidates: role, epoch, reservation only ---- */

@When[test]
@Test
func preparedBindingsCarryTheOfflineRoleAndReturnOnlyTheirOwnReservation(): Unit {
    let provider = ProfileProbeProvider()
    let roles = ArrayList<(HttpClientSecurityRole, HttpTlsRouteProfile)>()
    roles.add((HttpClientSecurityRole.Http1, HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())))
    roles.add((HttpClientSecurityRole.Http2, HttpTlsRouteProfile.prepareHttp2(provider, probeTrust())))
    roles.add((HttpClientSecurityRole.Adaptive, HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust())))
    for ((role, profile) in roles) {
        let binding = profile.prepareBinding()
        /* The role is the one fixed at offline preparation, not a caller label. */
        if (binding.role != role) { throw IllegalStateException("a binding published the wrong role") }
        if (binding.contextVersion != profile.contextVersion) {
            throw IllegalStateException("a binding did not carry its context epoch")
        }
        /* Discarding is idempotent and returns a provisional reservation only:
         * the profile stays publishable, which an activated pin returning would
         * have made impossible. */
        binding.discard()
        binding.discard()
        let lease = profile.pin()
        lease.release()
        if (!profile.retire()) { throw IllegalStateException("a discarded candidate sealed its source profile") }
    }
    if (provider.engines.load() != 0 || provider.validations.load() != 3) {
        throw IllegalStateException("preparing a binding changed the provider ledger")
    }
}

/* The temporary reservation is the only thing a discard may return: a repeated
 * discard must not free a later candidate's reservation. */
@When[test]
@Test
func aRepeatedDiscardCannotReleaseASiblingReservation(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareAdaptive(provider, probeTrust(),
        identity: probeIdentity(TlsPrivateKey.pkcs8([1, 2, 3, 4])))
    let first = profile.prepareBinding()
    first.discard()
    let second = profile.prepareBinding()
    first.discard()
    if (profile.retire()) {
        throw IllegalStateException("a repeated discard returned a newer candidate's reservation")
    }
    if (profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the credential went while a candidate was still provisional")
    }
    second.discard()
    if (!profile.retire() || !profile.preparedCredentialClosedForTest()) {
        throw IllegalStateException("the last candidate's discard did not release the generation")
    }
}

/* ---- the one claim: pin, original authority, then the provider factory ---- */

/* The pool stores this attempt's check; it does not invoke it here. Invoking it
 * is the pool rollback's decision, and it reconciles the exact use. */
@When[test]
private func preparedOpening(profile: HttpTlsRouteProfile, lease: HttpTlsRouteLease,
    terminal: ReceiptTerminal, authority: () -> Unit, checks: CapturedChecks): Unit {
    let memory = DirectMemoryStream()
    let wire = HttpDuplex(memory, memory, terminal)
    let _ = profile.authenticatePrepared(lease, profile.preparedHandshaker(),
        HttpOrigin.parse("https://192.0.2.44/"), wire, authority, { check => checks.add(check) }, IOOptions())
}

@When[test]
@Test
func aRefusedOpeningAuthorityPreventsFactoryEntryAndStopsTheAcquiredWireOnce(): Unit {
    for (role in ["h1", "h2", "adaptive"]) {
        let provider = ProfileProbeProvider()
        let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
        let profile = prepareLeaseProbe(role, provider, probeIdentity(source))
        let lease = profile.pin()
        let terminal = ReceiptTerminal()
        let checks = CapturedChecks()
        let refusal = IOException(IOErrorKind.Closed, 0)
        let thrown = @AssertThrows[IOException](preparedOpening(profile, lease, terminal, { => throw refusal },
            checks))
        if (!refEq(thrown, refusal) || thrown.kind != IOErrorKind.Closed) {
            throw IllegalStateException("the original stop was replaced by another failure")
        }
        /* The authority is read immediately before the factory: no engine was
         * created, and the raw wire this attempt took was stopped exactly once. */
        if (provider.engines.load() != 0) { throw IllegalStateException("a stopped opening entered the factory") }
        if (terminal.aborts.load() != 1) { throw IllegalStateException("the acquired wire was not stopped once") }
        /* That stop is only accepted once the wire really says it retired. */
        terminal.confirmed = true
        lease.release()
        if (!profile.retire()) { throw IllegalStateException("a proven-clean refusal left the generation charged") }
        if (terminal.aborts.load() != 2) { throw IllegalStateException("the retry did not reuse the same owner") }
        source.close()
    }
}

@When[test]
@Test
func anOpenAuthorityReachesTheFactoryExactlyOnce(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust())
    let lease = profile.pin()
    let terminal = ReceiptTerminal()
    let checks = CapturedChecks()
    let _ = @AssertThrows[IllegalStateException](preparedOpening(profile, lease, terminal, { => () }, checks))
    @Expect(checks.registered == 1)
    if (provider.engines.load() != 1) { throw IllegalStateException("the factory was not entered exactly once") }
    if (terminal.aborts.load() != 1) { throw IllegalStateException("a refused factory left the wire open") }
    /* The wire itself must confirm before the attempt may read as retired. */
    terminal.confirmed = true
    lease.release()
    if (!profile.retire()) { throw IllegalStateException("a proven factory refusal left the generation charged") }
}

/* The pin is re-read at the last boundary, not only at entry: a generation
 * sealed after the opening was already admitted is refused at the claim, and
 * the wire it had taken is stopped once.
 *
 * Releasing the lease is not itself a retirement witness. The counted use is
 * returned only when the wire's own terminal proves physical retirement, so
 * while that witness is absent the generation must stay charged — identical
 * to the ordinary assembled path, not a prepared-path exception. */
@When[test]
@Test
func aLeaseSealedAfterEntryRefusesTheFactoryAtTheClaim(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    let lease = profile.pin()
    let terminal = ReceiptTerminal()
    let memory = DirectMemoryStream()
    let wire = HttpDuplex(memory, memory, terminal)
    let _ = @AssertThrows[IllegalStateException](profile.authenticatePrepared(lease, profile.preparedHandshaker(),
        HttpOrigin.parse("https://192.0.2.44/"), wire, { => () }, { _ => lease.release() }, IOOptions()))
    if (!lease.isReleased) { throw IllegalStateException("the fixture did not seal the generation") }
    if (provider.engines.load() != 0) { throw IllegalStateException("a sealed generation entered the factory") }
    if (terminal.aborts.load() != 1) { throw IllegalStateException("a refused claim left the wire open") }
    @Expect(profile.unsettledUses() == 1)
    @Expect(!profile.retire())
    /* That seal retried the exact same wire owner, and it still had no
     * physical witness, so the use stayed charged. */
    if (terminal.aborts.load() != 2) { throw IllegalStateException("the seal did not retry the same wire owner") }
    @Expect(profile.unsettledUses() == 1)
    /* The same owner now really retires the wire; the charge is returned once. */
    terminal.confirmed = true
    @Expect(profile.retire())
    @Expect(profile.unsettledUses() == 0)
    if (terminal.aborts.load() != 3) { throw IllegalStateException("the recovery did not reuse the same wire owner") }
}

/* A stale generation is refused at the boundary, before it takes the pool's
 * wire: the caller keeps the resource it still owns. */
@When[test]
@Test
func aStalePreparedLeaseIsRefusedBeforeItTakesTheCallersWire(): Unit {
    let provider = ProfileProbeProvider()
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust())
    let lease = profile.pin()
    lease.release()
    let terminal = ReceiptTerminal()
    let checks = CapturedChecks()
    let _ = @AssertThrows[IllegalStateException](preparedOpening(profile, lease, terminal, { => () }, checks))
    @Expect(checks.registered == 0)
    if (provider.engines.load() != 0 || terminal.aborts.load() != 0) {
        throw IllegalStateException("a stale generation touched the caller's wire or the factory")
    }
}

@When[test]
private class RefusingProofTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    private let clockValue: Clock
    let aborts = AtomicInt64(0)
    let diagnostic = IOException(IOErrorKind.Faulted, 0, nativeStatus: 5)
    /* Reported by the endpoint, flipped by the stop itself: the proof is a
     * consequence of attempting the stop, not a state the fixture asserts
     * before the stop happened. */
    private var proof = false

    init(clockValue!: Clock = ProfileProbeClock()) { this.clockValue = clockValue }

    public prop clock: Clock { get() { clockValue } }
    public func close(options!: IOOptions = IOOptions()): Unit { () }
    /* The stop releases the endpoint first and then raises its own
     * `Faulted(0,5)`; the diagnostic never describes the release. */
    public func abort(): Unit {
        aborts.fetchAdd(1)
        proof = true
        throw diagnostic
    }
    public func isClosed(): Bool { proof }
    public func physicalRetirementConfirmed(): Bool { proof }
}

/*
 * The review's P2 shape: the raw stop raises `Faulted(0,5)` while the endpoint
 * independently proves release. That is a diagnostic plus proof, not an
 * unproven stop. The exact attempt is settled on the proof alone, the raised
 * diagnostic keeps its own identity and is never replayed, and the caller's
 * primary failure stays the one it already had.
 */
@When[test]
@Test
func aDiagnosticWithIndependentEndpointProofStillRetiresTheExactAttempt(): Unit {
    let provider = ProfileProbeProvider()
    let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
    let profile = HttpTlsRouteProfile.prepareHttp11(provider, probeTrust(), identity: probeIdentity(source))
    let lease = profile.pin()
    let terminal = RefusingProofTerminal()
    let memory = DirectMemoryStream()
    let wire = HttpDuplex(memory, memory, terminal)
    let stop = CancellationSource()
    stop.cancel()
    let checks = CapturedChecks()
    /* Stopped before the factory: the primary failure is the stop, raised by
     * the ordinary options check, and no engine is created. */
    let failure = @AssertThrows[IOException](profile.authenticatePrepared(lease, profile.preparedHandshaker(),
        HttpOrigin.parse("https://192.0.2.44/"), wire, { => () }, { check => checks.add(check) },
        IOOptions(token: stop.token)))
    /* The surfaced cause is the attempt's own stop, raised before the factory.
     * The raw stop's diagnostic is neither the surfaced failure nor folded
     * into it: the release it contradicts was proven. */
    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
    @Expect(!refEq(failure, terminal.diagnostic))
    @Expect(failure.nativeStatus != terminal.diagnostic.nativeStatus)
    @Expect(provider.engines.load() == 0)
    /* One attempted stop; its diagnostic is not the verdict, its proof is. */
    @Expect(terminal.aborts.load() == 1)
    @Expect(profile.unsettledUses() == 0)
    @Expect(checks.registered == 1)
    @Expect(checks.proven())
    lease.release()
    @Expect(profile.retire())
    @Expect(profile.preparedCredentialClosedForTest())
    source.close()
}

/* ---- a prepared factory refusal keeps the use until the raw owner recovers ---- */

/*
 * A factory refusal is not itself proof that the raw wire retired. When the
 * acquired stop refuses, the generation stays charged under the exact receipt
 * and wire owner; only a real, later raw stop reconciled through the same
 * combined receipt returns it. Nothing here simulates an owner or retries the
 * handshake silently.
 */
@When[test]
@Test
func aPreparedFactoryRefusalStaysChargedUntilTheRawOwnerReallyRecovers(): Unit {
    let provider = ProfileProbeProvider()
    let source = TlsPrivateKey.pkcs8([1, 2, 3, 4])
    let profile = HttpTlsRouteProfile.prepareHttp2(provider, probeTrust(), identity: probeIdentity(source))
    let lease = profile.pin()
    let memory = DirectMemoryStream()
    let terminal = RefusingAbortTerminal(clockValue: memory.clock)
    let wire = HttpDuplex(memory, memory, terminal)
    provider.refuseEngine = Some(TlsException(TlsErrorCode.UnsupportedCapability, "injected factory refusal"))
    let checks = CapturedChecks()
    let failure = @AssertThrows[TlsException](profile.authenticatePrepared(lease, profile.preparedHandshaker(),
        HttpOrigin.parse("https://192.0.2.44/"), wire, { => () }, { check => checks.add(check) }, IOOptions()))
    @Expect(failure.tlsCode == TlsErrorCode.UnsupportedCapability)
    /* Exactly one factory entry that ended in the refusal, and exactly one
     * attempted raw stop of the wire this attempt had taken. */
    @Expect(provider.engines.load() == 1 && terminal.aborts.load() == 1)
    /* The registered check is this attempt's, and it refuses while the raw stop
     * has no proof: the pool must not report the row retired yet. */
    @Expect(checks.registered == 1)
    @Expect(!checks.proven())
    /* The check asked the exact retained owner once — it is never swept. */
    @Expect(terminal.aborts.load() == 2)
    /* While that use is pending, its generation pin has not been returned, so
     * the copied credential cannot be cleared either. */
    @Expect(!lease.isReleased && !profile.isRetired)
    @Expect(profile.unsettledUses() == 1)
    lease.release()
    /* The profile's own settle pass retries that same owner once more. */
    @Expect(!profile.retire())
    @Expect(terminal.aborts.load() == 3)
    @Expect(profile.unsettledUses() == 1)
    @Expect(!profile.preparedCredentialClosedForTest())
    /* The same owner really recovers; the registered check now proves it and
     * retires the exact attempt, so the generation can settle. */
    terminal.refuseAbort = false
    terminal.proof = true
    @Expect(checks.proven())
    @Expect(profile.retire())
    @Expect(profile.preparedCredentialClosedForTest())
    @Expect(profile.unsettledUses() == 0)
    source.close()
}

@When[test]
private class CapturedChecks {
    var registered = 0
    private let checks = ArrayList<() -> Unit>()

    func add(check: () -> Unit): Unit {
        registered++
        checks.add(check)
    }

    /* Whether the pool can retire this exact row right now. */
    func proven(): Bool {
        for (check in checks) {
            try { check() } catch (_: Exception) { return false } catch (_: Error) { return false }
        }
        true
    }
}
