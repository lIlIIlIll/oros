/*
 * Regression tests for the opt-in authenticated TLS protocol selection.
 *
 * The pinned upstream rule is Wirestack `selectHttpNegotiatedProtocol`
 * (`src/internal/http1/http2_connection_pool.cj`) at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea: offer `h2` first and
 * `http/1.1` second, route an absent selection to HTTP/1.1, and fail closed on
 * a selected name the client did not offer. The cases below keep that rule and
 * add what Oros requires of the result value: one transfer of the authenticated
 * duplex to exactly one existing protocol owner, no cleartext fallback, and a
 * rejected handshake that retires both the TLS engine and the TCP stream.
 *
 * Every fixture is a real public capability: a scripted `TlsEngine` driven
 * through the production `TlsSession` pump, a scripted `TcpDialer` that yields a
 * real `oros.io` duplex stream, and a recording terminal for the dialed stream.
 * No native archive, socket or resolver participates.
 */

package oros.http.secure

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.http.{Http1ClientRequest, Http1PoolPolicy, Http1RequestAttempt, Http1RequestFailureStage,
    Http2Connection, Http2PoolPolicy, HttpAdaptiveClient,
    HttpAdaptiveSecuringAssembly, HttpAssemblyErrorCode, HttpAssemblyException, HttpAuthenticatedSelection,
    HttpCleartextAssembly, HttpClient, HttpClientConnection, HttpConnectionAssembly, HttpDuplex,
    HttpGuardedDirectSecuringAssembly, HttpLimits, HttpMethod, HttpOrigin, HttpPoolRetirementMode,
    HttpProtocolAcquisitionFailure, HttpRoute}
@When[test]
import oros.io.{AdmittedRequest, AttachedProvider, CapabilitySet, Completion, DirectResource, EngineLimits, IOErrorKind,
    IOException, IOOptions, OperationRequest, ProviderBinding, ProviderEngine, ProviderHost, StreamViews}
@When[test]
import oros.net.{Resolver, TcpConnection, TcpDialer, TcpListener}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import oros.tls.{TlsCapabilities, TlsCertificate, TlsCertificateChain, TlsClientContext, TlsClientContextPreflight,
    TlsEngine, TlsErrorCode, TlsException, TlsHandshakeInfo, TlsHandshakeReporting, TlsHandshakeStep,
    TlsPlaintextRead, TlsPlaintextWrite,
    TlsProvider, TlsProviderManifest, TlsReferenceIdentity, TlsRuntimeSnapshot, TlsServerContext, TlsShutdownStep,
    TlsTrustPolicy, TlsVersion}
@When[test]
import std.collection.ArrayList
@When[test]
import std.net.IPSocketAddress
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.time.MonoTime
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- handshake facts ---- */

/*
 * A complete handshake report. `verifiedReferenceIdentity` is what the provider
 * claims to have enforced; it is the value the assembly compares, so a fixture
 * that omits or misnames it produces exactly the failure a real provider would.
 */
@When[test]
private func reportedHandshake(protocol: ?String, reference: ?String): TlsHandshakeInfo {
    TlsHandshakeInfo(TlsVersion.Tls13, "TLS_AES_128_GCM_SHA256", protocol, false,
        TlsProviderManifest("scripted", "1", "fingerprint", "scripted", "0", 0x63fu64),
        requestedServerName: Some("peer.example.test"), verifiedReferenceIdentity: reference)
}

/* ---- scripted provider and engine ---- */

/*
 * A provider that reports capabilities and returns one scripted engine. It owns
 * no archive and starts no native work, so these cases run without AWS-LC.
 */
@When[test]
private open class ScriptedProvider <: TlsProvider {
    private let manifestValue = TlsProviderManifest("scripted", "1", "fingerprint", "scripted", "0", 0x63fu64)
    private let engine: ScriptedHandshakeEngine
    let engines = AtomicInt64(0)
    let closes = AtomicInt64(0)
    var refuseCreate: ?TlsException = None

    init(engine: ScriptedHandshakeEngine) { this.engine = engine }

    /* One engine instance is scripted per provider, so its close count is the
     * retirement evidence this fixture can report. */
    func handshakeEngine(): ScriptedHandshakeEngine { engine }

    public func manifest(): TlsProviderManifest { manifestValue }

    public func capabilities(): TlsCapabilities {
        TlsCapabilities.fromManifest(manifestValue, systemTrustAvailable: true)
    }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        TlsRuntimeSnapshot(manifestValue, "scripted", "scripted", false, "none",
            Array<String>(), Array<String>(), Array<String>())
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine {
        if (let Some(refused) <- refuseCreate) { throw refused }
        engines.fetchAdd(1)
        engine
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        throw IllegalStateException("this fixture never accepts")
    }

    public func fillSecureRandom(output: Array<Byte>): Unit { () }

    public func close(): Unit { closes.fetchAdd(1) }
}

@When[test]
private class OfflineScriptedProvider <: ScriptedProvider & TlsClientContextPreflight {
    let validations = AtomicInt64(0)

    init(engine: ScriptedHandshakeEngine) { super(engine) }

    public func validateClientContext(context: TlsClientContext): Unit {
        if (!manifest().sameProviderInstance(context.capabilities.manifest)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "test context belongs to another provider")
        }
        @Expect(context.alpnProtocols().size <= 1)
        validations.fetchAdd(1)
    }
}

/*
 * One handshake, then plaintext identity: the engine completes the handshake on
 * the first step, reports the scripted facts once, and copies a fixed byte for
 * every plaintext read so the HTTP/2 preface write can be observed on the wire.
 */
@When[test]
private class ScriptedHandshakeEngine <: TlsEngine & TlsHandshakeReporting {
    private let protocol: ?String
    private let reference: ?String
    private let failHandshakeWith: ?TlsErrorCode
    private var pending = 0
    private var stepped = false
    let closes = AtomicInt64(0)
    let written = ArrayList<Byte>()
    var onClose: () -> Unit = { => () }

    init(protocol: ?String, reference: ?String, failHandshakeWith!: ?TlsErrorCode = None<TlsErrorCode>) {
        this.protocol = protocol
        this.reference = reference
        this.failHandshakeWith = failHandshakeWith
    }

    public func handshakeStep(): TlsHandshakeStep {
        if (!stepped) {
            stepped = true
            match (failHandshakeWith) {
                case Some(code) => throw TlsException(code, "scripted handshake refusal")
                case None => ()
            }
            pending += 3
        }
        TlsHandshakeStep.Complete
    }

    public func handshakeInfo(): TlsHandshakeInfo {
        reportedHandshake(protocol, reference)
    }

    public func pendingCiphertext(): Int64 { pending }

    public func drainCiphertext(destination: Array<Byte>): Int64 {
        let count = min(pending, destination.size)
        pending -= count
        count
    }

    public func feedCiphertext(source: ByteView): Int64 { source.size }

    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        if (destination.size == 0) { return TlsPlaintextRead.WantRead }
        destination[0] = b'p'
        TlsPlaintextRead.Data(1)
    }

    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        for (index in 0..source.size) { written.add(source[index]) }
        pending += source.size
        TlsPlaintextWrite.Consumed(source.size)
    }

    public func shutdownStep(): TlsShutdownStep {
        pending += 2
        TlsShutdownStep.Complete
    }

    public func close(): Unit { closes.fetchAdd(1); onClose() }

    public func isClosed(): Bool { closes.load() > 0 }
}

/* ---- scripted dialer over a real oros.io duplex stream ---- */

/*
 * One dialed stream per call. The binding answers every ordinary request with
 * "no progress" and records the terminal close, so the cases can tell a
 * transferred owner from a discarded one without any protocol traffic.
 */
@When[test]
private class SelectionStreamBinding <: ProviderBinding {
    let attaches = AtomicInt64(0)
    let closes = AtomicInt64(0)
    let writes = AtomicInt64(0)
    var refuseClose = false
    var requestHead = ByteView.empty

    public func attach(host: ProviderHost): AttachedProvider { SelectionStreamAdapter(host, this) }

    func noteAttach(): Unit { attaches.fetchAdd(1) }
    func noteClose(): Unit { closes.fetchAdd(1) }
    func noteWrite(): Unit { writes.fetchAdd(1) }
}

@When[test]
private class SelectionStreamAdapter <: AttachedProvider {
    private let host: ProviderHost
    private let owner: SelectionStreamBinding

    init(host: ProviderHost, owner: SelectionStreamBinding) {
        this.host = host
        this.owner = owner
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        match (admitted.request) {
            case ReadSeq(into, capacity) =>
                let source = owner.requestHead
                if (capacity < source.size) { throw IllegalArgumentException("test request does not fit the read buffer") }
                for (index in 0..source.size) { into[index] = source[index] }
                let settled = host.decideBeforeDelegation(admitted.admission,
                    Completion(0, transferred: source.size, value: source.size))
                host.publish(admitted.admission, settled, true)
            case Close =>
                owner.noteClose()
                let outcome = if (owner.refuseClose) {
                    Completion.forIOFailure(IOErrorKind.Faulted.statusCode, 0, nativeStatus: 5)
                } else { Completion(0) }
                host.publish(admitted.admission, outcome, true)
            case WriteSeq(source) =>
                owner.noteWrite()
                let decided = host.decideBeforeDelegation(admitted.admission,
                    Completion(0, transferred: source.size, value: source.size))
                host.publish(admitted.admission, decided, true)
            case _ => host.publish(admitted.admission, Completion(0, transferred: 0, value: 0), true)
        }
    }

    public func shutdown(): Unit { () }
}

/*
 * A dialer that hands back one engine-backed duplex stream per connect and
 * counts what happened, so a case can assert both "we dialed once" and "the
 * dialed stream was retired" without reaching into the assembly.
 */
@When[test]
private class SelectionDialer <: TcpDialer {
    private let clockValue: Clock
    private let engine: ProviderEngine
    let connects = AtomicInt64(0)
    let binding = SelectionStreamBinding()
    var beforeReturn: ?() -> Unit = None
    private var views: ?StreamViews = None

    init(clockValue: Clock) {
        this.clockValue = clockValue
        engine = ProviderEngine(EngineLimits(16384, 8, 8), clockValue)
    }

    public prop clock: Clock { get() { clockValue } }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connects.fetchAdd(1)
        binding.noteAttach()
        let stream = engine.bindStream(binding, CapabilitySet(CapabilitySet.StreamDuplexOperations, 64, 4096))
        views = Some(stream)
        if (let Some(pause) <- beforeReturn) { pause() }
        TcpConnection(IPSocketAddress("127.0.0.1", 4096), peer, stream)
    }

    func shutdown(): Unit { engine.shutdown() }

    func streamClosed(): Bool {
        match (views) {
            case Some(value) => value.direct.isClosed()
            case None => false
        }
    }
}

/* A fixture resolver: the case never touches DNS, and the dialed address is
 * the documented documentation address for this origin name. */
@When[test]
private class SelectionResolver <: Resolver {
    private let clockValue: Clock
    let calls = AtomicInt64(0)

    init(clockValue: Clock) { this.clockValue = clockValue }

    public prop clock: Clock { get() { clockValue } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        calls.fetchAdd(1)
        [IPSocketAddress("192.0.2.44", port)]
    }
}

/* The engine and its scoped tasks exist only inside an explicit Oros scope, so
 * every case runs its fixture there and joins it before returning. */
@When[test]
private func withSelection(body: (SelectionDialer) -> Unit): Unit {
    spawnScoped {
        let dialer = SelectionDialer(SelectionClock())
        try { body(dialer) } finally { dialer.shutdown() }
    }.await()
}

@When[test]
private func verifyLateDirectTlsClaim(role: String, dialer: SelectionDialer): Unit {
    let provider = OfflineScriptedProvider(ScriptedHandshakeEngine(Some(role), Some("192.0.2.44")))
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
    let h1 = role == "h1" || role == "guarded"
    let profile = if (h1) { HttpTlsRouteProfile.prepareHttp11(provider, trust) }
        else { HttpTlsRouteProfile.prepareHttp2(provider, trust) }
    let lease = profile.pin()
    let sibling = profile.pin()
    let endpoint = HttpOrigin.parse("https://192.0.2.44/")
    if (role != "guarded") { dialer.beforeReturn = Some(lease.release) }
    let open = { =>
        if (h1) {
            let assembly = profile.http11Assembly(lease, dialer)
            if (role == "guarded") {
                let _ = assembly.assembleGuarded(endpoint, { wire => lease.release(); wire }, { _ => () },
                    IOOptions())
            } else { let _ = assembly.assemble(endpoint) }
        } else {
            let assembly = profile.http2Assembly(lease, dialer)
            if (role == "connect") { let _ = assembly.connect(endpoint) } else { let _ = assembly.assemble(endpoint) }
        }
    }
    try {
        let _ = @AssertThrows[IllegalStateException](open())
        @Expect(dialer.connects.load() == 1 && dialer.binding.closes.load() == 1 && dialer.streamClosed())
        @Expect(dialer.binding.writes.load() == 0 && provider.engines.load() == 0 && provider.validations.load() == 1)
        @Expect(lease.isReleased && !sibling.isReleased)
    } finally {
        lease.release()
        sibling.release()
    }
}

@When[test]
@Test
func sealedLeaseCannotEnterTheClientFactoryAfterReturningADirectWire(): Unit {
    for (role in ["h1", "guarded", "connect", "assemble"]) {
        withSelection({ dialer => verifyLateDirectTlsClaim(role, dialer) })
    }
}

@When[test]
private class SelectionClock <: Clock {
    private var current: MonotonicInstant = SystemClock().now()

    public func now(): MonotonicInstant { current }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("this clock installs no alarms")
    }
}

/* The h2-first profile and an explicit HTTP/1.1 profile, both trusted locally. */
@When[test]
private func selectionContext(provider: TlsProvider, alpn: Array<String>): TlsClientContext {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
    TlsClientContext.builder(provider.capabilities()).trust(trust).alpn(alpn).build()
}

/* The adaptive profile's context: the same h2-first offer, explicitly able to
 * accept an absent selection. */
@When[test]
private func adaptiveContext(provider: TlsProvider): TlsClientContext {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
    TlsClientContext.builder(provider.capabilities()).trust(trust).alpn(["h2", "http/1.1"])
        .optionalAlpnSelection().build()
}

@When[test]
private func scriptedProvider(protocol: ?String, reference: ?String,
    failHandshakeWith!: ?TlsErrorCode = None<TlsErrorCode>): ScriptedProvider {
    ScriptedProvider(ScriptedHandshakeEngine(protocol, reference, failHandshakeWith: failHandshakeWith))
}

@When[test]
private let selectionOrigin = "https://peer.example.test:8443/binary"

@When[test]
private func expectSelectionCode(code: TlsErrorCode, action: () -> Unit): Unit {
    try {
        action()
    } catch (error: TlsException) {
        if (error.tlsCode == code) { return }
        throw IllegalStateException("TLS code ${error.tlsCode} != ${code}")
    }
    throw IllegalStateException("no TLS failure, expected ${code}")
}

/* The refused transfer must also not have claimed the duplex, so the next
 * assertion still sees a result that can be transferred. */
@When[test]
private func abortHttp1(selection: HttpTlsProtocolSelection): Unit {
    let connection = selection.intoHttp1()
    connection.close(options: IOOptions())
}

@When[test]
private func abortHttp2(selection: HttpTlsProtocolSelection): Unit {
    let connection = selection.intoHttp2()
    connection.abort()
}

@When[test]
private func expectSelectionRejected(action: () -> Unit): Unit {
    try {
        action()
    } catch (_: IllegalArgumentException) {
        return
    }
    throw IllegalStateException("expected a refused ALPN profile")
}

/* ---- pure selection rule ---- */

@When[test]
@Test
func absentAlpnSelectionStaysOnHttp11AndUnknownNamesFailClosed(): Unit {
    /* RFC 7301: an absent selection leaves the protocol as negotiated before
     * any ALPN, which for this profile is the HTTP/1.1 fallback. It is never
     * reported as "no protocol". */
    if (selectedHttpProtocol(None) != HttpTlsProtocol.Http11) {
        throw IllegalStateException("an absent ALPN selection must stay on HTTP/1.1")
    }
    if (selectedHttpProtocol(Some("h2")) != HttpTlsProtocol.Http2 ||
        selectedHttpProtocol(Some("http/1.1")) != HttpTlsProtocol.Http11) {
        throw IllegalStateException("the two offered names must map to their own protocol")
    }
    /* A peer that selects a name the client never offered is a protocol
     * failure, never an HTTP/1.1 connection. */
    for (unknown in ["h3", "h2c", "HTTP/2", ""]) {
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = selectedHttpProtocol(Some(unknown))
        })
    }
}

/* ---- profile validation happens before any dial ---- */

@When[test]
@Test
func everyProfileRefusesAContextItCannotRoute(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let resolver = SelectionResolver(dialer.clock)
        /* The h2-first selector requires the exact offered pair, in order. */
        for (offered in [Array<String>(), ["h2"], ["http/1.1", "h2"], ["h2", "http/1.1", "h3"]]) {
            let context = selectionContext(provider, offered)
            expectSelectionRejected({ =>
                let _ = HttpTlsProtocolSelector(provider, context, dialer, resolver: Some(resolver))
            })
        }
        /* An explicit HTTP/1.1 assembly does not accept an h2 context. */
        expectSelectionRejected({ =>
            let _ = HttpsAssembly(provider, selectionContext(provider, ["h2"]), dialer, resolver: Some(resolver))
        })
        /* Nor does an explicit HTTP/2 connector accept HTTP/1.1. */
        expectSelectionRejected({ =>
            let _ = Http2TlsConnector(provider, selectionContext(provider, ["http/1.1"]), dialer,
                resolver: Some(resolver))
        })
        /* The strict pair context is refused too: the adaptive profile must be
         * able to observe an absent selection rather than fail on it. */
        expectSelectionRejected({ =>
            let _ = HttpTlsProtocolSelector(provider, selectionContext(provider, ["h2", "http/1.1"]), dialer,
                resolver: Some(resolver))
        })
        /* And a strict assembly refuses an optional context. */
        expectSelectionRejected({ =>
            let _ = HttpsAssembly(provider, adaptiveContext(provider), dialer, resolver: Some(resolver))
        })
        /* Selection never dials when the profile itself is refused. */
        if (dialer.connects.load() != 0) { throw IllegalStateException("a refused profile dialed") }
    }
}

/* ---- selection runs one handshake and names the outcome ---- */

@When[test]
@Test
func negotiatedH2SelectionReportsHttp2AndTransfersOnce(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let selection = selector.select(HttpOrigin.parse(selectionOrigin))
        if (selection.protocol != HttpTlsProtocol.Http2) {
            throw IllegalStateException("an h2 selection must report HTTP/2")
        }
        if (selection.handshake.negotiatedAlpn != Some("h2") ||
            selection.handshake.verifiedReferenceIdentity != Some("peer.example.test")) {
            throw IllegalStateException("the selection must retain the handshake evidence")
        }
        if (dialer.connects.load() != 1) { throw IllegalStateException("selection must dial exactly once") }
        /* The HTTP/2 result is the only one this value can be read as. */
        try {
            let _ = selection.intoHttp1()
            throw IllegalStateException("an h2 result was readable as HTTP/1.1")
        } catch (_: IllegalStateException) {}
        let h2 = selection.intoHttp2()
        /* A second transfer would run a second protocol over one handshake. */
        try {
            let _ = selection.intoHttp2()
            throw IllegalStateException("the authenticated duplex was transferred twice")
        } catch (_: IllegalStateException) {}
        h2.abort()
        if (!dialer.streamClosed()) { throw IllegalStateException("aborting h2 must retire the stream") }
    }
}

@When[test]
@Test
func negotiatedHttp11SelectionReportsHttp11AndTransfersOnce(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("http/1.1"), Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let selection = selector.select(HttpOrigin.parse(selectionOrigin))
        if (selection.protocol != HttpTlsProtocol.Http11) {
            throw IllegalStateException("an http/1.1 selection must report HTTP/1.1")
        }
        try {
            let _ = selection.intoHttp2()
            throw IllegalStateException("an HTTP/1.1 result was readable as h2")
        } catch (_: IllegalStateException) {}
        let h1 = selection.intoHttp1(limits: HttpLimits())
        try {
            let _ = selection.intoHttp1()
            throw IllegalStateException("the authenticated duplex was transferred twice")
        } catch (_: IllegalStateException) {}
        h1.close(options: IOOptions())
        if (!dialer.streamClosed()) { throw IllegalStateException("closing h1 must retire the stream") }
    }
}

@When[test]
@Test
func anAbsentSelectionStillProducesAUsableHttp11Result(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(None<String>, Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let selection = selector.select(HttpOrigin.parse(selectionOrigin))
        if (selection.protocol != HttpTlsProtocol.Http11 || selection.handshake.negotiatedAlpn.isSome()) {
            throw IllegalStateException("an absent selection must be reported as HTTP/1.1 with no protocol")
        }
        /* It is still the one authenticated duplex, not a cleartext one. */
        selection.abort()
        if (!dialer.streamClosed()) { throw IllegalStateException("aborting the selection must retire the stream") }
    }
}

@When[test]
@Test
func anUnknownSelectionRetiresTheEngineAndTheStream(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h3"), Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = selector.select(HttpOrigin.parse(selectionOrigin))
        })
        if (!dialer.streamClosed()) { throw IllegalStateException("a refused selection left the stream open") }
        if (provider.handshakeEngine().closes.load() == 0) {
            throw IllegalStateException("a refused selection left the engine open")
        }
    }
}

/* ---- no fallback after trust or identity failure ---- */

@When[test]
@Test
func identityAndTrustFailuresNeverFallBackToTheOtherProtocol(): Unit {
    /* Identity mismatch on an h2 selection, an unreported reference identity,
     * and a handshake that fails before any selection is reported. */
    for (which in 0..3) {
        withSelection { dialer =>
            let protocol: ?String = if (which == 2) { None<String> } else if (which == 1) {
                Some("http/1.1")
            } else {
                Some("h2")
            }
            let reference: ?String = if (which == 1) { None<String> } else if (which == 2) {
                Some("peer.example.test")
            } else {
                Some("other.example.test")
            }
            let certificateFailure = which == 2
            let provider = scriptedProvider(protocol, reference,
                failHandshakeWith: if (certificateFailure) { Some(TlsErrorCode.CertificateExpired) } else {
                    None<TlsErrorCode>
                })
            let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
                resolver: Some(SelectionResolver(dialer.clock)))
            expectSelectionCode(if (certificateFailure) { TlsErrorCode.CertificateExpired } else {
                TlsErrorCode.IdentityMismatch
            }, { =>
                let _ = selector.select(HttpOrigin.parse(selectionOrigin))
            })
            /* One dial: no second attempt, so no fallback handshake happened. */
            if (dialer.connects.load() != 1) { throw IllegalStateException("a failed selection dialed again") }
            if (!dialer.streamClosed()) { throw IllegalStateException("a failed selection left the stream open") }
        }
    }
}

/* ---- explicit callers keep their own rule ---- */

@When[test]
@Test
func ordinaryHttpsWorksWithAProviderThatRefusesOfflineProfilePreparation(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(None<String>, Some("peer.example.test"))
        let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
        for (prepare in [
            { => HttpTlsRouteProfile.prepareHttp11(provider, trust) },
            { => HttpTlsRouteProfile.prepareHttp2(provider, trust) },
            { => HttpTlsRouteProfile.prepareAdaptive(provider, trust) }
        ]) {
            let failure = @AssertThrows[TlsException](prepare())
            @Expect(failure.tlsCode == TlsErrorCode.UnsupportedCapability)
        }
        @Expect(dialer.connects.load() == 0 && provider.engines.load() == 0)
        let assembly = HttpsAssembly(provider, selectionContext(provider, Array<String>()), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let duplex = assembly.assemble(HttpOrigin.parse(selectionOrigin))
        duplex.resource.abort()
        @Expect(dialer.connects.load() == 1 && provider.engines.load() == 1 && dialer.streamClosed())
    }
}

@When[test]
@Test
func explicitHttp11KeepsItsEmptyOfferToleranceAndRejectsH2Selection(): Unit {
    /* The documented explicit-HTTP/1.1 rule: an empty offer may negotiate
     * nothing, and that is still an HTTP/1.1 connection. */
    withSelection { dialer =>
        let provider = scriptedProvider(None<String>, Some("peer.example.test"))
        let assembly = HttpsAssembly(provider, selectionContext(provider, Array<String>()), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let duplex = assembly.assemble(HttpOrigin.parse(selectionOrigin))
        duplex.resource.abort()
        if (!dialer.streamClosed()) { throw IllegalStateException("an explicit HTTP/1.1 duplex was not retired") }
    }
    /* An explicit HTTP/1.1 caller never accepts an h2 selection. */
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let assembly = HttpsAssembly(provider, selectionContext(provider, ["http/1.1"]), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = assembly.assemble(HttpOrigin.parse(selectionOrigin))
        })
        if (!dialer.streamClosed()) { throw IllegalStateException("a refused HTTP/1.1 assembly left the stream open") }
    }
}

@When[test]
@Test
func explicitHttp2NeverAcceptsAnAbsentOrHttp11Selection(): Unit {
    for (which in 0..3) {
        withSelection { dialer =>
            let protocol: ?String = if (which == 0) { None<String> } else if (which == 1) {
                Some("http/1.1")
            } else {
                Some("h2")
            }
            let provider = scriptedProvider(protocol, Some("peer.example.test"))
            let connector = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer,
                resolver: Some(SelectionResolver(dialer.clock)))
            if (protocol == Some("h2")) {
                /* The single accepted case still has to hand over a usable
                 * unstarted connection over the same authenticated duplex. */
                let h2 = connector.connect(HttpOrigin.parse(selectionOrigin))
                h2.abort()
                if (!dialer.streamClosed()) { throw IllegalStateException("aborting h2 did not retire the stream") }
            } else {
                expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
                    let _ = connector.connect(HttpOrigin.parse(selectionOrigin))
                })
                if (!dialer.streamClosed()) { throw IllegalStateException("a refused h2 connect left the stream open") }
            }
        }
    }
}

/* ---- a non-secure origin is refused before the dialer ---- */

@When[test]
@Test
func aCleartextOriginIsRefusedBeforeAnyDial(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        try {
            let _ = selector.select(HttpOrigin.parse("http://example.test/"))
            throw IllegalStateException("a cleartext origin reached TLS selection")
        } catch (error: HttpAssemblyException) {
            if (!(error.code == HttpAssemblyErrorCode.InvalidOrigin)) { throw error }
        }
        if (dialer.connects.load() != 0) { throw IllegalStateException("a cleartext origin dialed") }
    }
}

/* ---- retirement evidence and the shared tunnel seam ---- */

/*
 * `DefaultHttp1TlsHandshaker`-like behaviour on refusal is the upstream rule
 * (Wirestack aborted the transport with `AbortReason.ProtocolFailure` and
 * rethrew the original error). Here the two halves must stay separately
 * observable: the native receipt proves engine release, and the Direct
 * transport stop is a distinct fact.
 */
@When[test]
@Test
func aRejectedSelectionProvesNativeRetirementAndStopsTheTransport(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h3"), Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = selector.select(HttpOrigin.parse(selectionOrigin))
        })
        /* Native release is proven by the engine's own close, which the session
         * only performs once; the stream terminal is the separate Direct fact. */
        if (provider.handshakeEngine().closes.load() != 1) {
            throw IllegalStateException("the native engine was not retired exactly once")
        }
        if (!dialer.streamClosed()) { throw IllegalStateException("the Direct transport was not stopped") }
    }
}

@When[test]
@Test
func aTrustFailureAlsoRetiresBothHalvesWithoutASecondDial(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"),
            failHandshakeWith: Some(TlsErrorCode.CertificateUntrusted))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        expectSelectionCode(TlsErrorCode.CertificateUntrusted, { =>
            let _ = selector.select(HttpOrigin.parse(selectionOrigin))
        })
        if (dialer.connects.load() != 1) { throw IllegalStateException("a trust failure dialed again") }
        if (!dialer.streamClosed()) { throw IllegalStateException("a trust failure left the stream open") }
    }
}

/* A delivered selection can prove its own native retirement, and that proof is
 * independent of the pool-level protocol claim. */
@When[test]
@Test
func aDeliveredSelectionReportsItsNativeRetirementAfterAbort(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let selector = HttpTlsProtocolSelector(provider, adaptiveContext(provider), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let selection = selector.select(HttpOrigin.parse(selectionOrigin))
        selection.abort()
        selection.requireNativeRetirement()
        if (!dialer.streamClosed()) { throw IllegalStateException("the transport was not stopped") }
    }
}

/* The two adapters declare disjoint protocols, so a route can refuse a mismatch
 * before any dial; the declarations are backed by the per-call ALPN check. */
@When[test]
@Test
func adaptersDeclareTheOneProtocolTheyCanEnforce(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let resolver = SelectionResolver(dialer.clock)
        let h1 = HttpsAssembly(provider, selectionContext(provider, ["http/1.1"]), dialer, resolver: Some(resolver))
        let h2 = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer, resolver: Some(resolver))
        if (h1.negotiatedProtocol != "http/1.1") { throw IllegalStateException("HTTP/1.1 adapter mislabelled") }
        if (h2.negotiatedProtocol != "h2") { throw IllegalStateException("HTTP/2 adapter mislabelled") }
    }
}

/* The connector's pool-facing entry points hand out the same strict h2 duplex
 * that `connect` wraps, and refuse anything else. */
@When[test]
@Test
func theHttp2ConnectorHandsOutOnlyNegotiatedH2(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let connector = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        let wire = connector.assemble(HttpOrigin.parse(selectionOrigin))
        wire.resource.abort()
        if (!dialer.streamClosed()) { throw IllegalStateException("the assembled h2 duplex was not retired") }
    }
    withSelection { dialer =>
        let provider = scriptedProvider(Some("http/1.1"), Some("peer.example.test"))
        let connector = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer,
            resolver: Some(SelectionResolver(dialer.clock)))
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = connector.assemble(HttpOrigin.parse(selectionOrigin))
        })
    }
}

/* Records that the adapter invoked the retirement check it was handed. */
@When[test]
private class RetirementProbe {
    let calls = AtomicInt64(0)

    func record(check: () -> Unit): Unit {
        check()
        calls.fetchAdd(1)
    }
}

/* A tunnel duplex takes the same authentication path and the same strict
 * check; the retirement check is registered before the engine exists. The wire
 * here is a real dialed `oros.io` duplex, as a proxy tunnel would supply. */
@When[test]
@Test
func theHttp2ConnectorAuthenticatesATunnelOnlyForH2(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
        let connector = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer)
        let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        /* The adapter must run the registered check before any engine exists, so
         * the probe records that it was called by invoking it right here. */
        let probe = RetirementProbe()
        let secured = connector.authenticateTunnel(HttpOrigin.parse(selectionOrigin),
            HttpDuplex.of(wire.views.direct), { check => probe.record(check) }, IOOptions())
        if (probe.calls.load() == 0) { throw IllegalStateException("the retirement check was not registered first") }
        secured.resource.abort()
        if (!dialer.streamClosed()) { throw IllegalStateException("a refused tunnel left the duplex open") }
    }
    withSelection { dialer =>
        let provider = scriptedProvider(Some("http/1.1"), Some("peer.example.test"))
        let connector = Http2TlsConnector(provider, selectionContext(provider, ["h2"]), dialer)
        let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = connector.authenticateTunnel(HttpOrigin.parse(selectionOrigin),
                HttpDuplex.of(wire.views.direct), { check => check() }, IOOptions())
        })
        if (!dialer.streamClosed()) { throw IllegalStateException("a refused tunnel left the duplex open") }
    }
}

/* ---- adaptive handoff on an already guarded duplex ---- */

/*
 * `HttpAdaptiveTlsAssembly` never dials: core supplies the guarded duplex. The
 * cases below pass a real dialed `oros.io` duplex through a route that owns the
 * only dial, and assert the returned two-way choice and the identity evidence.
 */
@When[test]
@Test
func adaptiveAdoptionReportsTheProtocolTlsActuallySelected(): Unit {
    for ((protocol, expected) in [(Some("h2"), true), (Some("http/1.1"), false), (None<String>, false)]) {
        withSelection { dialer =>
            let provider = scriptedProvider(protocol, Some("peer.example.test"))
            let adapter = HttpAdaptiveTlsAssembly(provider, adaptiveContext(provider))
            let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
            let selection = adapter.authenticateAdaptive(HttpOrigin.parse(selectionOrigin),
                HttpDuplex.of(wire.views.direct), { check => check() }, IOOptions())
            let isH2 = match (selection) {
                case HttpAuthenticatedSelection.Http2(_) => true
                case HttpAuthenticatedSelection.Http1(_) => false
            }
            if (isH2 != expected) { throw IllegalStateException("adaptive choice did not follow ALPN") }
            selection.duplex.resource.abort()
            if (!dialer.streamClosed()) { throw IllegalStateException("the selected duplex was not retired") }
            if (dialer.connects.load() != 1) { throw IllegalStateException("adaptive handoff dialed") }
        }
    }
}

/* A refused selection must retire the guarded duplex and never try the other
 * protocol: one dial, one engine, both halves stopped. */
@When[test]
@Test
func adaptiveRefusalRetiresTheGuardedDuplexWithoutRedial(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h3"), Some("peer.example.test"))
        let adapter = HttpAdaptiveTlsAssembly(provider, adaptiveContext(provider))
        let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        expectSelectionCode(TlsErrorCode.NoSharedAlpn, { =>
            let _ = adapter.authenticateAdaptive(HttpOrigin.parse(selectionOrigin),
                HttpDuplex.of(wire.views.direct), { check => check() }, IOOptions())
        })
        if (dialer.connects.load() != 1) { throw IllegalStateException("a refusal dialed again") }
        if (!dialer.streamClosed()) { throw IllegalStateException("a refusal left the guarded duplex open") }
        if (provider.handshakeEngine().closes.load() != 1) {
            throw IllegalStateException("a refusal did not retire the native engine once")
        }
    }
}

/* Trust and identity failures are outcomes, not fallbacks. */
@When[test]
@Test
func adaptiveIdentityFailureNeverFallsBackToTheOtherProtocol(): Unit {
    withSelection { dialer =>
        let provider = scriptedProvider(Some("h2"), Some("other.example.test"))
        let adapter = HttpAdaptiveTlsAssembly(provider, adaptiveContext(provider))
        let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        expectSelectionCode(TlsErrorCode.IdentityMismatch, { =>
            let _ = adapter.authenticateAdaptive(HttpOrigin.parse(selectionOrigin),
                HttpDuplex.of(wire.views.direct), { check => check() }, IOOptions())
        })
        if (dialer.connects.load() != 1) { throw IllegalStateException("an identity failure dialed again") }
        if (!dialer.streamClosed()) { throw IllegalStateException("an identity failure left the duplex open") }
    }
}

@When[test]
@Test
func adaptiveAssemblyRequiresAnExplicitH2FirstOptionalContext(): Unit {
    let provider = scriptedProvider(Some("h2"), Some("peer.example.test"))
    let strict = selectionContext(provider, ["h2", "http/1.1"])
    let _ = @AssertThrows[IllegalArgumentException](HttpAdaptiveTlsAssembly(provider, strict))
}

/* ---- the prepared binding authenticates a supplied wire under its own role ---- */

/*
 * `prepareBinding` fixes the role offline and shares the one configured
 * handshaker. The prepared path then authenticates the pool's already acquired
 * wire: exactly one factory entry, the role TLS was prepared for, and a result
 * whose own terminal settles the generation.
 */
@When[test]
@Test
func preparedBindingAuthenticatesItsSuppliedWireAndSettlesOnRealRetirement(): Unit {
    /* The origin is an address literal, so the reference TLS must verify is
     * the IP form, not the bare text. The fixture reports what it enforced. */
    let reference = "ip:192.0.2.44"
    for ((expectedH2, protocol) in [(false, Some("http/1.1")), (true, Some("h2"))]) {
        withSelection { dialer =>
            let provider = OfflineScriptedProvider(ScriptedHandshakeEngine(protocol, Some(reference)))
            let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(Array<Byte>(32, repeat: 7))]))
            let profile = if (expectedH2) { HttpTlsRouteProfile.prepareHttp2(provider, trust) }
                else { HttpTlsRouteProfile.prepareHttp11(provider, trust) }
            let binding = profile.prepareBinding()
            @Expect(binding.contextVersion == profile.contextVersion)
            let lease = profile.pin()
            let probe = PreparedRetirementProbe()
            let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
            let selection = profile.authenticatePrepared(lease, profile.preparedHandshaker(),
                HttpOrigin.parse("https://192.0.2.44/"), HttpDuplex.of(wire.views.direct), { => () },
                { check => probe.record(check) }, IOOptions())
            @Expect(probe.calls.load() == 1)
            let isH2 = match (selection) {
                case HttpAuthenticatedSelection.Http2(_) => true
                case HttpAuthenticatedSelection.Http1(_) => false
            }
            @Expect(isH2 == expectedH2)
            @Expect(provider.engines.load() == 1 && provider.validations.load() == 1)
            selection.duplex.resource.abort()
            @Expect(provider.handshakeEngine().closes.load() == 1)
            /* A provisional candidate still keeps the generation open; only its
             * own discard returns it, and that does not seal the profile. */
            binding.discard()
            lease.release()
            @Expect(profile.retire())
        }
    }
}

/* The prepared path registers exactly one retirement check, and it is the
 * receipt's native half rather than an unproven close. */
@When[test]
private class PreparedRetirementProbe {
    let calls = AtomicInt64(0)
    func record(check: () -> Unit): Unit { calls.fetchAdd(1) }
}

@When[test]
private class FailingRawAcquisition <: DirectResource {
    private let duplex: HttpDuplex
    let attempts = AtomicInt64(0)
    let failure = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    var refuse = true
    init(duplex: HttpDuplex) { this.duplex = duplex }
    public prop clock: Clock { get() { duplex.clock } }
    public func isClosed(): Bool { duplex.resource.isClosed() }
    public func close(options!: IOOptions = IOOptions()): Unit { duplex.resource.close(options: options) }
    public func abort(): Unit {
        attempts.fetchAdd(1)
        if (refuse) { throw failure }
        duplex.resource.abort()
    }
}

@When[test]
private class AdoptTestWire <: HttpConnectionAssembly {
    let terminal: FailingRawAcquisition
    var beforeDelivery: () -> Unit = { => () }
    private let duplex: HttpDuplex
    init(duplex: HttpDuplex) {
        this.duplex = duplex
        terminal = FailingRawAcquisition(duplex)
    }
    public prop clock: Clock { get() { duplex.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        beforeDelivery()
        HttpDuplex(duplex.reader, duplex.writer, terminal)
    }
}

@When[test]
private func cleanupPanic(): OutOfMemoryError {
    try {
        let impossible = blackBox(Array<Byte>(Int64.Max, repeat: 0)).size
        throw IllegalStateException("expected an allocation Error, allocated ${impossible} bytes")
    } catch (error: OutOfMemoryError) { error }
}

@When[test]
@Test
func routedAdaptiveFailureKeepsRawAndNativeRefusalsIndependent(): Unit {
    for (panic in [false, true]) {
        withSelection { dialer =>
            let provider = scriptedProvider(Some("h3"), Some("peer.example.test"))
            let exception = IllegalStateException("native retirement exception")
            let error = cleanupPanic()
            provider.handshakeEngine().onClose = { =>
                if (panic) { throw error }
                throw exception
            }
            let wire = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
            let route = AdoptTestWire(HttpDuplex.of(wire.views.direct))
            let adapter = HttpAdaptiveTlsAssembly(provider, adaptiveContext(provider))
            let client = HttpRoute(route, adaptive: Some(adapter))
            try {
                let failure = @AssertThrows[HttpProtocolAcquisitionFailure](client.selectProtocol(selectionOrigin))
                let primary = (failure.primary as TlsException).getOrThrow()
                @Expect(primary.tlsCode, TlsErrorCode.NoSharedAlpn)
                @Expect(refEq(@AssertThrows[IOException](failure.checkTransportRetirement()), route.terminal.failure))
                if (panic) {
                    @Expect(refEq(@AssertThrows[OutOfMemoryError](failure.checkSecurityRetirement()), error))
                } else {
                    @Expect(refEq(@AssertThrows[IllegalStateException](failure.checkSecurityRetirement()), exception))
                }
                @Expect(route.terminal.attempts.load(), 1)
                @Expect(provider.engines.load(), 1)
                @Expect(provider.handshakeEngine().closes.load(), 1)
            } finally { wire.views.direct.abort() }
        }
    }
}

@When[test]
@Test
func strictHttpsPoolDoesNotRefundADirectWireAfterRefusedNativeCreation(): Unit {
    withSelection { dialer =>
        let resolver = SelectionResolver(dialer.clock)
        let provider = scriptedProvider(Some("http/1.1"), Some("peer.example.test"))
        let refusal = TlsException(TlsErrorCode.ProviderFailure, "engine creation refused after checkout")
        provider.refuseCreate = Some(refusal)
        dialer.binding.refuseClose = true
        let https = HttpsAssembly(provider, selectionContext(provider, ["http/1.1"]), dialer, resolver: Some(resolver))
        let client = HttpClient(HttpRoute(HttpCleartextAssembly(dialer), secure: Some(https)),
            poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
                maximumIdleConnections: 0, maximumWaiters: 0)))
        let request = Http1ClientRequest(HttpMethod("GET"))
        let failed = @AssertThrows[TlsException](client.request(selectionOrigin, request))
        @Expect(refEq(refusal, failed))
        @Expect(dialer.connects.load(), 1)
        let unavailable = @AssertThrows[HttpAssemblyException](client.request(selectionOrigin, request))
        @Expect(unavailable.code == HttpAssemblyErrorCode.MessageFailed)
        @Expect(dialer.connects.load(), 1)
    }
}

@When[test]
private class StopAfterAuthentication <: HttpAdaptiveSecuringAssembly {
    private let inner: HttpAdaptiveTlsAssembly
    private let stop: CancellationSource

    init(inner: HttpAdaptiveTlsAssembly, stop: CancellationSource) { this.inner = inner; this.stop = stop }

    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        let selected = inner.authenticateAdaptive(origin, wire, registerRetirementCheck, options)
        stop.cancel()
        selected
    }
}

@When[test]
@Test
func adaptiveLateStopRetriesOnlyCiphertextAndReturnsItsOriginalPoolCharge(): Unit {
    withSelection { dialer =>
        let raw = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        let provider = scriptedProvider(Some("http/1.1"), Some("peer.example.test"))
        let route = AdoptTestWire(HttpDuplex.of(raw.views.direct))
        let stop = CancellationSource()
        let adapter = StopAfterAuthentication(HttpAdaptiveTlsAssembly(provider, adaptiveContext(provider)), stop)
        let client = HttpAdaptiveClient(HttpRoute(route, adaptive: Some(adapter)),
            policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
        let request = Http1ClientRequest(HttpMethod("GET"))
        try {
            let failure = @AssertThrows[HttpProtocolAcquisitionFailure](client.request(selectionOrigin, request,
                options: IOOptions(token: stop.token)))
            let cancelled = (failure.primary as IOException).getOrThrow()
            @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Expect(refEq(@AssertThrows[IOException](failure.checkTransportRetirement()), route.terminal.failure))
            @Expect(client.observationSnapshot().quarantined, 1)
            @Expect(route.terminal.attempts.load(), 1)
            @Expect(provider.handshakeEngine().closes.load(), 1)
            route.terminal.refuse = false
            client.close()
            @Expect(client.observationSnapshot().quarantined, 0)
            @Expect(dialer.streamClosed())
            @Expect(route.terminal.attempts.load(), 2)
            @Expect(provider.handshakeEngine().closes.load(), 1)
        } finally { raw.views.direct.abort() }
    }
}

@When[test]
private class RefusedGuardedOpening <: HttpGuardedDirectSecuringAssembly {
    private let raw: AdoptTestWire
    let failure = IllegalStateException("TLS failed after acquiring the wire")

    init(raw: AdoptTestWire) { this.raw = raw }
    public prop clock: Clock { get() { raw.clock } }
    public func assemble(_: HttpOrigin, options!: IOOptions): HttpDuplex {
        throw IllegalStateException("pooled direct HTTPS did not guard acquisition")
    }

    public func assembleGuarded(origin: HttpOrigin, guardWire: (HttpDuplex) -> HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        registerRetirementCheck({ => () })
        try { guardWire(raw.assemble(origin, options: options)).resource.abort() }
        catch (error: IOException) { if (!refEq(error, raw.terminal.failure)) { throw error } }
        throw failure
    }
}

@When[test]
@Test
func repeatedCloseCanRecoverAGuardedOpeningWithoutRewritingItsEarlierFailure(): Unit {
    withSelection { dialer =>
        let tcp = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
        let raw = AdoptTestWire(HttpDuplex.of(tcp.views.direct))
        let secure = RefusedGuardedOpening(raw)
        let client = HttpClient(HttpRoute(raw, secure: Some(secure)))
        try {
            let primary = @AssertThrows[IllegalStateException](client.request(selectionOrigin,
                Http1ClientRequest(HttpMethod("GET"))))
            @Expect(refEq(primary, secure.failure))
            @Expect(raw.terminal.attempts.load(), 1)
            let generation = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            let firstClose = @AssertThrows[IOException](client.close())
            @Expect(refEq(firstClose, raw.terminal.failure))
            @Expect(raw.terminal.attempts.load(), 2)
            @Expect(!generation.isRetired && !dialer.streamClosed())
            raw.terminal.refuse = false
            let replayed = @AssertThrows[IOException](client.close())
            @Expect(refEq(replayed, firstClose))
            @Expect(generation.isRetired && dialer.streamClosed())
            @Expect(raw.terminal.attempts.load(), 3)
            @Expect(dialer.connects.load(), 1)
        } finally { tcp.views.direct.abort() }
    }
}

@When[test]
@Test
func guardedFailureOnlyProvidesAnAssemblyStageAfterActualOwnerRetirement(): Unit {
    for (refuses in [true, false]) {
        withSelection { dialer =>
            let tcp = dialer.connect(IPSocketAddress("192.0.2.44", 443), options: IOOptions())
            let raw = AdoptTestWire(HttpDuplex.of(tcp.views.direct))
            raw.terminal.refuse = refuses
            let secure = RefusedGuardedOpening(raw)
            let client = HttpClient(HttpRoute(raw, secure: Some(secure)))
            try {
                match (client.requestAttempt(HttpOrigin.parse(selectionOrigin), Http1ClientRequest(HttpMethod("GET")))) {
                    case Http1RequestAttempt.Response(_) => throw IllegalStateException("failed route was delivered")
                    case Http1RequestAttempt.Failed(error, stage) =>
                        @Expect(refEq(error, secure.failure))
                        @Expect(match (stage) {
                            case Some(Http1RequestFailureStage.Assembly) => !refuses
                            case None => refuses
                            case _ => false
                        })
                }
                @Expect(dialer.streamClosed(), !refuses)
                @Expect(raw.terminal.attempts.load(), 1)
            } finally {
                raw.terminal.refuse = false
                client.close()
            }
        }
    }
}

@When[test]
@Test
func stoppedCheckoutRetainsTheReturnedResourceForExactCloseRecovery(): Unit {
    withSelection { dialer =>
        let tcp = dialer.connect(IPSocketAddress("192.0.2.44", 80), options: IOOptions())
        let raw = AdoptTestWire(HttpDuplex.of(tcp.views.direct))
        let client = HttpClient(HttpRoute(raw))
        let stop = CancellationSource()
        let request = Http1ClientRequest(HttpMethod("GET"))
        raw.beforeDelivery = stop.cancel
        try {
            let cancelled = @AssertThrows[IOException](client.request("http://192.0.2.44/late",
                request, options: IOOptions(token: stop.token)))
            @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Expect(raw.terminal.attempts.load(), 1)
            let generation = client.retireGeneration(HttpPoolRetirementMode.Graceful)
            @Expect(!generation.isRetired && !dialer.streamClosed())
            raw.terminal.refuse = false
            client.close()
            @Expect(generation.isRetired && dialer.streamClosed())
            @Expect(raw.terminal.attempts.load(), 2)
            @Expect(dialer.connects.load(), 1)
        } finally { tcp.views.direct.abort() }
    }
}

@When[test]
private class FaultOrderingListener <: TcpListener {
    private let tcp: TcpConnection
    private let gate = Monitor()
    private var handedOff = false
    private var pending = false
    private var closed = false
    let selectedFault: IOException

    init(tcp: TcpConnection, kind: IOErrorKind) {
        this.tcp = tcp
        selectedFault = IOException(kind, 0, nativeStatus: 5)
    }

    public prop localAddress: IPSocketAddress { get() { tcp.localAddress } }
    public prop clock: Clock { get() { tcp.views.direct.clock } }

    public func accept(options!: IOOptions): TcpConnection {
        synchronized(gate) {
            if (!handedOff) { handedOff = true; return tcp }
            // Select the accept result before the HTTP worker fails, then
            // hold publication until its reaper actually closes the listener.
            pending = true
            gate.notifyAll()
            awaitServerWitness(gate, { => closed })
            throw selectedFault
        }
    }

    func waitForAccept(): Unit {
        synchronized(gate) { awaitServerWitness(gate, { => pending }) }
    }

    public func close(): Unit {
        synchronized(gate) { closed = true; gate.notifyAll() }
    }
}

@When[test]
@Test
func independentAcceptFailureSurvivesWorkerRetirementEvenWhenKindIsClosed(): Unit {
    for (kind in [IOErrorKind.Other, IOErrorKind.Closed]) {
        let dialer = SelectionDialer(SystemClock())
        dialer.binding.requestHead = ByteView("GET /held HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let tcp = dialer.connect(IPSocketAddress("192.0.2.44", 80), options: IOOptions())
        let listener = FaultOrderingListener(tcp, kind)
        let worker = IllegalArgumentException("first handler failed")
        let server = HttpServer(listener, HttpServerHandlers(
            { _, _ => listener.waitForAccept(); throw worker },
            { _, _ => throw IllegalStateException("cleartext fixture unexpectedly dispatched HTTP/2") }))
        try {
            let outcome = @AssertThrows[Exception](spawnScoped { server.serve() }.await())
            @Expect(refEq(outcome, listener.selectedFault))
            for (_ in 0..2) {
                let terminal = @AssertThrows[IllegalArgumentException](server.close())
                @Expect(refEq(terminal, worker))
            }
            let resources = server.resourceSnapshot()
            @Expect(resources.connections + resources.activeHandlers + resources.retainedGenerations, 0)
            @Expect(dialer.binding.closes.load(), 1)
        } finally { dialer.shutdown() }
    }
}

@When[test]
private class RefusesListenerTerminal <: TcpListener {
    private let gate = Monitor()
    private let time = SystemClock()
    private var started = false
    let refused = IOException(IOErrorKind.Other, 0, nativeStatus: 5)
    let closeCalls = AtomicInt64(0)

    public prop clock: Clock { get() { time } }
    public prop localAddress: IPSocketAddress { get() { IPSocketAddress("192.0.2.44", 80) } }

    public func accept(options!: IOOptions): TcpConnection {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                started = true
                gate.notifyAll()
                while (true) {
                    options.checkActive(clock)
                    gate.wait()
                }
            }
            throw IllegalStateException("accept escaped without a recorded stop")
        })
    }

    func awaitAccept(): Unit { synchronized(gate) { while (!started) { gate.wait() } } }

    public func close(): Unit {
        closeCalls.fetchAdd(1)
        throw refused
    }
}

@When[test]
@Test
func refusedListenerCloseStopsPendingAcceptAndReplaysTheOriginalFailure(): Unit {
    let listener = RefusesListenerTerminal()
    let server = HttpServer(listener, HttpServerHandlers(
        { _, _ => throw IllegalStateException("listener had no peers") },
        { _, _ => throw IllegalStateException("listener had no peers") }))
    let serving = spawnScoped { server.serve() }
    listener.awaitAccept()
    for (_ in 0..2) {
        let failure = @AssertThrows[IOException](server.close())
        @Expect(refEq(failure, listener.refused))
    }
    let stopped = @AssertThrows[IOException](serving.await())
    @Expect(stopped.kind == IOErrorKind.Cancelled && stopped.transferred == 0)
    @Expect(listener.closeCalls.load(), 1)
}

@When[test]
private class ServerFailureArrival {
    private let gate = Monitor()
    private var arrived = false

    func signal(): Unit { synchronized(gate) { arrived = true; gate.notifyAll() } }
    func awaitArrival(): Unit { synchronized(gate) { awaitServerWitness(gate, { => arrived }) } }
}

@When[test]
private func awaitServerWitness(gate: Monitor, reached: () -> Bool): Unit {
    let bound = MonoTime.now() + 5 * Duration.second
    while (!reached()) {
        let remaining = bound - MonoTime.now()
        if (remaining <= Duration.Zero) { throw IllegalStateException("server fixture did not reach the required gate") }
        gate.wait(timeout: remaining)
    }
}

@When[test]
@Test
func serverTerminalReportsTheSamePriorityToTheCloserAndItsFollowers(): Unit {
    verifyServerStopFailures(workerFails: true)
    verifyServerStopFailures(workerFails: false)
}

@When[test]
private func verifyServerStopFailures(workerFails!: Bool): Unit {
    let dialer = SelectionDialer(SystemClock())
    dialer.binding.requestHead = ByteView("GET /fenced HTTP/1.1\r\nHost: example.test\r\n\r\n")
    dialer.binding.refuseClose = true
    let raw = dialer.connect(IPSocketAddress("192.0.2.44", 80), options: IOOptions())
    let listener = FaultOrderingListener(raw, IOErrorKind.Closed)
    let registered = ServerFailureArrival()
    let fencing = ServerFailureArrival()
    let follower = ServerFailureArrival()
    let worker = IllegalArgumentException("joined worker failure")
    let subscriber = IllegalArgumentException("cancellation subscriber failure")
    let server = HttpServer(listener, HttpServerHandlers({ _, options =>
        let registration = options.token.subscribe({ =>
            fencing.signal()
            follower.awaitArrival()
            throw subscriber
        })
        try {
            registered.signal()
            follower.awaitArrival()
            if (workerFails) { throw worker }
            throw IOException(IOErrorKind.Cancelled, 0)
        } finally { registration.unsubscribe() }
    }, { _, _ => throw IllegalStateException("unexpected h2 dispatch") }))
    try {
        let serving = spawnScoped { server.serve() }
        registered.awaitArrival()
        listener.waitForAccept()
        let first = spawnScoped { server.close() }
        fencing.awaitArrival()
        let another = spawnScoped { follower.signal(); server.close() }
        let firstFailure = @AssertThrows[Exception](first.await())
        let concurrentFailure = @AssertThrows[Exception](another.await())
        let repeatedFailure = @AssertThrows[Exception](server.close())
        @Expect(refEq(firstFailure, concurrentFailure) && refEq(firstFailure, repeatedFailure))
        if (workerFails) { @Expect(refEq(firstFailure, worker)) }
        else {
            let native = (firstFailure as IOException).getOrThrow()
            @Expect(native.kind == IOErrorKind.Faulted && native.nativeStatus == 5 && native.transferred == 0)
        }
        let acceptFailure = @AssertThrows[IOException](serving.await())
        @Expect(refEq(acceptFailure, listener.selectedFault))
        // This provider reports a faulted terminal without confirming physical
        // close. Repeated server close must neither synthesize nor refund it.
        @Expect(dialer.binding.closes.load(), 1)
        @Expect(server.resourceSnapshot().connections, 1)
    } finally { dialer.shutdown() }
}
