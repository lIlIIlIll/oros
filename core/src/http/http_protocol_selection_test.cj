/*
 * Regression tests for the adaptive adoption seam: one guarded duplex in, one
 * closed protocol choice out.
 *
 * These cases exercise the core half only — the `HttpRoute` factor that opens
 * the single raw or CONNECT duplex and hands it to an adaptive security
 * assembly. The security assembly is a fixture here, so the cases prove the
 * acquisition/ownership contract without depending on any TLS provider: that a
 * refused CONNECT never reaches security, that the same retirement charge
 * carries the tunnel, and that a late failure neither redials nor resolves.
 *
 * The real TLS half lives in `oros.http.secure`'s own tests and its independent
 * peer; neither replaces the other.
 */

package oros.http

@When[test]
import oros.bytes.ByteView
@When[test]
import oros.concurrent.{CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.collection.ArrayList
@When[test]
import std.sync.{AtomicInt64, Monitor}
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- fixtures ---- */

@When[test]
private class SelectionClock <: Clock {
    private var current: MonotonicInstant = SystemClock().now()

    public func now(): MonotonicInstant { current }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        throw IllegalStateException("this clock installs no alarms")
    }
}

/* A scripted duplex: the proxy peer's reply on the read side, a recording write
 * side, and a terminal that reports whether it was retired. */
@When[test]
private class SeamReader <: DirectReader {
    private let reply: Array<Byte>
    private let clockValue = SelectionClock()
    private var offset: Int64 = 0

    init(reply: String) { this.reply = reply.toArray() }

    public prop clock: Clock { get() { clockValue } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let remaining = reply.size - offset
        if (remaining <= 0) { return 0 }
        let count = min(remaining, destination.size)
        for (index in 0..count) { destination[index] = reply[offset + index] }
        offset += count
        count
    }
}

@When[test]
private class SeamWriter <: DirectWriter {
    private let clockValue = SelectionClock()
    let bytes = ArrayList<Byte>()

    public prop clock: Clock { get() { clockValue } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        for (index in 0..source.size) { bytes.add(source[index]) }
        source.size
    }
}

@When[test]
private class SeamTerminal <: DirectResource {
    private let clockValue = SelectionClock()
    let aborts = AtomicInt64(0)
    var stop: () -> Unit = { => () }
    var beforeClose: () -> Unit = { => () }

    public prop clock: Clock { get() { clockValue } }
    public func close(options!: IOOptions): Unit { beforeClose(); abort() }
    public func abort(): Unit { aborts.fetchAdd(1); stop() }
    public func isClosed(): Bool { aborts.load() > 0 }
}

@When[test]
private class SeamDuplex {
    let reader: SeamReader
    init(reply!: String = "HTTP/1.1 200 Connection Established\r\n\r\n") { reader = SeamReader(reply) }
    let writer = SeamWriter()
    let terminal = SeamTerminal()

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* The proxy's refusal: its own status and reason, no origin involvement. */
@When[test]
private class SeamRefusingProxy {
    let reader = SeamReader("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
    let writer = SeamWriter()
    let terminal = SeamTerminal()

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* A cleartext assembly that returns one scripted proxy duplex and counts how
 * many times it was asked for a connection. */
@When[test]
private class SeamCleartext <: HttpConnectionAssembly {
    private let clockValue: Clock
    let connects = AtomicInt64(0)
    var target: ?HttpOrigin = None
    private let open: () -> HttpDuplex

    init(open: () -> HttpDuplex, clockValue!: Clock = SelectionClock()) {
        this.open = open
        this.clockValue = clockValue
    }

    public prop clock: Clock { get() { clockValue } }

    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        connects.fetchAdd(1)
        target = Some(origin)
        open()
    }
}

/* The adaptive assembly under test: it records what it was handed and returns a
 * scripted choice. It never acquires a connection of its own. */
@When[test]
private class SeamAdaptive <: HttpAdaptiveSecuringAssembly {
    let calls = AtomicInt64(0)
    let retirementChecks = AtomicInt64(0)
    private let usesHttp2: Bool
    private let failure: ?Exception

    init(usesHttp2!: Bool = false, failure!: ?Exception = None<Exception>) {
        this.usesHttp2 = usesHttp2
        this.failure = failure
    }

    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        calls.fetchAdd(1)
        registerRetirementCheck({ => let _ = retirementChecks.fetchAdd(1) })
        match (failure) {
            case Some(error) => throw error
            case None => ()
        }
        if (usesHttp2) { HttpAuthenticatedSelection.Http2(wire) } else { HttpAuthenticatedSelection.Http1(wire) }
    }
}

@When[test]
private func seamProxyConfig(): HttpProxyConfig {
    HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080))
}

@When[test]
private let seamOrigin = "https://peer.example.test/binary"

/* ---- direct raw acquisition ---- */

@When[test]
@Test
func adaptiveDirectHandsOverTheSingleCleartextDuplexItOpened(): Unit {
    let wire = SeamDuplex()
    let cleartext = SeamCleartext({ => wire.duplex() })
    let adaptive = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(adaptive))
    let selection = route.selectProtocol(seamOrigin)
    /* Exactly one acquisition, and the adapter saw it before deciding. */
    if (cleartext.connects.load() != 1) { throw IllegalStateException("adaptive direct did not open once") }
    let dialed = cleartext.target.getOrThrow()
    @Expect(!dialed.isSecure && dialed.host == "peer.example.test" && dialed.port == 443)
    @Expect(adaptive.calls.load(), 1)
    let carried = match (selection) {
        case HttpAuthenticatedSelection.Http1(value) => value
        case HttpAuthenticatedSelection.Http2(_) => throw IllegalStateException("wrong adaptive variant")
    }
    if (carried.resource.isClosed()) { throw IllegalStateException("the carried duplex was already retired") }
    selection.duplex.resource.abort()
    @Expect(wire.terminal.aborts.load(), 1)
}

@When[test]
@Test
func adaptiveConfigurationCannotAuthorizeTheStrictHttp11Path(): Unit {
    let cleartext = SeamCleartext({ => throw IllegalStateException("refused route dialed") })
    let unconfigured = HttpRoute(cleartext)
    let failure = @AssertThrows[HttpAssemblyException](unconfigured.selectProtocol(seamOrigin))
    @Expect(failure.code == HttpAssemblyErrorCode.SecureRouteUnavailable)
    let adaptive = HttpRoute(cleartext, adaptive: Some(SeamAdaptive()))
    @Expect(adaptive.selection(HttpOrigin.parse(seamOrigin)) == HttpRouteSelection.Refused)
    @Expect(cleartext.connects.load(), 0)
}

@When[test]
@Test
func adaptiveRefusesACleartextOriginBeforeOpening(): Unit {
    let cleartext = SeamCleartext({ => throw IllegalStateException("cleartext origin opened a connection") })
    let adaptive = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(adaptive))
    try {
        let _ = route.selectProtocol("http://peer.example.test/x")
        throw IllegalStateException("a cleartext origin reached adaptive selection")
    } catch (error: HttpAssemblyException) {
        if (!(error.code == HttpAssemblyErrorCode.InvalidOrigin)) { throw error }
    }
    if (cleartext.connects.load() != 0) { throw IllegalStateException("a cleartext origin opened a connection") }
}

/* ---- CONNECT ownership ---- */

@When[test]
@Test
func aRefusedConnectNeverReachesAdaptiveSecurity(): Unit {
    let proxy = SeamRefusingProxy()
    let cleartext = SeamCleartext({ => proxy.duplex() })
    let adaptive = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(adaptive), proxy: seamProxyConfig())
    try {
        let _ = route.selectProtocol(seamOrigin)
        throw IllegalStateException("a refused CONNECT produced an authenticated connection")
    } catch (error: HttpProxyConnectException) {
        /* The proxy's own status is preserved, not rewritten as an origin one. */
        if (error.status != 407) { throw IllegalStateException("proxy status was not preserved") }
    }
    /* Zero TLS work: the refusal is decided one layer below security. */
    if (adaptive.calls.load() != 0) { throw IllegalStateException("a refused CONNECT reached TLS") }
    if (cleartext.connects.load() != 1) { throw IllegalStateException("the proxy was dialed more than once") }
}

@When[test]
@Test
func anAcceptedConnectAuthenticatesTheTunnelOnOneCharge(): Unit {
    let proxy = SeamDuplex()
    let cleartext = SeamCleartext({ => proxy.duplex() })
    let adaptive = SeamAdaptive(usesHttp2: true)
    let route = HttpRoute(cleartext, adaptive: Some(adaptive), proxy: seamProxyConfig())
    let selection = route.selectProtocol(seamOrigin)
    if (let HttpAuthenticatedSelection.Http1(_) <- selection) { throw IllegalStateException("wrong CONNECT variant") }
    if (cleartext.connects.load() != 1) { throw IllegalStateException("CONNECT was dialed more than once") }
    if (adaptive.calls.load() != 1) { throw IllegalStateException("CONNECT did not authenticate exactly once") }
    /* The CONNECT request itself reached the proxy, and only it. */
    let written = String.fromUtf8(proxy.writer.bytes.toArray())
    if (!written.startsWith("CONNECT peer.example.test:443 HTTP/1.1")) {
        throw IllegalStateException("the outer CONNECT was not the proxy request")
    }
    if (written.contains("Proxy-Connection")) { throw IllegalStateException("caller proxy fields leaked") }
    selection.duplex.resource.abort()
    @Expect(proxy.terminal.aborts.load(), 1)
}

@When[test]
@Test
func aLateAdaptiveFailureRetiresTheTunnelAndNeverRedials(): Unit {
    let proxy = SeamDuplex()
    let cleartext = SeamCleartext({ => proxy.duplex() })
    let primary = IllegalStateException("late selection failure")
    let adaptive = SeamAdaptive(failure: Some(primary))
    let route = HttpRoute(cleartext, adaptive: Some(adaptive), proxy: seamProxyConfig())
    let failure = @AssertThrows[IllegalStateException](route.selectProtocol(seamOrigin))
    @Expect(refEq(failure, primary))
    /* One dial, one authentication, and the security check really ran. */
    if (cleartext.connects.load() != 1) { throw IllegalStateException("a failure dialed again") }
    if (adaptive.calls.load() != 1) { throw IllegalStateException("a failure authenticated twice") }
    if (adaptive.retirementChecks.load() != 1) { throw IllegalStateException("retirement was not registered") }
    @Expect(proxy.terminal.aborts.load(), 1)
}

@When[test]
@Test
func cancelledRawAcquisitionCannotEnterTheAdaptiveAuthenticator(): Unit {
    let stop = CancellationSource()
    let raw = SeamDuplex()
    let cleartext = SeamCleartext({ => stop.cancel(); raw.duplex() })
    let adaptive = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(adaptive))
    let failure = @AssertThrows[IOException](route.selectProtocol(seamOrigin, options: IOOptions(token: stop.token)))
    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
    @Expect(adaptive.calls.load(), 0)
    @Expect(cleartext.connects.load(), 1)
    @Expect(raw.terminal.aborts.load(), 1)
}

@When[test]
@Test
func adaptiveProxyRefusalKeepsItsStatusWhenThePhysicalCloseFails(): Unit {
    let raw = SeamRefusingProxy()
    let fault = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    raw.terminal.stop = { => throw fault }
    let cleartext = SeamCleartext({ => raw.duplex() })
    let adaptive = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(adaptive), proxy: seamProxyConfig())
    let rejection = @AssertThrows[HttpProxyConnectException](route.selectProtocol(seamOrigin))
    @Expect(rejection.status, 407u16)
    @Expect(rejection.reason, "Proxy Authentication Required")
    @Expect(refEq(@AssertThrows[IOException](rejection.checkTransportRetirement()), fault))
    @Expect(adaptive.calls.load(), 0)
    @Expect(cleartext.connects.load(), 1)
}

@When[test]
@Test
func malformedTunnelAndFailedAbortKeepOneUnwrappedCauseAndOneRawAttempt(): Unit {
    let raw = SeamDuplex(reply: "invalid status line\r\n\r\n")
    let abort = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    raw.terminal.stop = { => throw abort }
    let cleartext = SeamCleartext({ => raw.duplex() })
    let security = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(security), proxy: seamProxyConfig())
    let failure = @AssertThrows[HttpProtocolAcquisitionFailure](route.selectProtocol(seamOrigin))
    @Expect((failure.primary as Http1ParseException).isSome())
    @Expect(refEq(@AssertThrows[IOException](failure.checkTransportRetirement()), abort))
    failure.checkSecurityRetirement()
    @Expect(raw.terminal.aborts.load(), 1)
    @Expect(security.calls.load(), 0)
    @Expect(cleartext.connects.load(), 1)
}

@When[test]
@Test
func nestedProxyAssemblyFailureBeforeBindingKeepsItsOwnRetirementEvidence(): Unit {
    let lower = SeamDuplex(reply: "invalid status line\r\n\r\n")
    let abort = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    lower.terminal.stop = { => throw abort }
    let cleartext = SeamCleartext({ =>
        let _ = connectHttp1(lower.duplex(), HttpOrigin.parse(seamOrigin))
        throw IllegalStateException("malformed lower CONNECT succeeded")
    })
    let security = SeamAdaptive()
    let route = HttpRoute(cleartext, adaptive: Some(security), proxy: seamProxyConfig())
    let failure = @AssertThrows[Http1ExchangeRetirementFailure](route.selectProtocol(seamOrigin))
    @Expect((failure.primary as Http1ParseException).isSome())
    @Expect(refEq(@AssertThrows[IOException](failure.rethrowRetirement()), abort))
    @Expect(lower.terminal.aborts.load(), 1)
    @Expect(security.calls.load(), 0)
    @Expect(cleartext.connects.load(), 1)
}

@When[test]
private class SeamChoosingAdapter <: HttpAdaptiveSecuringAssembly {
    private let select: (HttpDuplex, IOOptions) -> HttpAuthenticatedSelection

    init(select: (HttpDuplex, IOOptions) -> HttpAuthenticatedSelection) { this.select = select }

    public func authenticateAdaptive(_: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        registerRetirementCheck({ => () })
        select(wire, options)
    }
}

@When[test]
@Test
func lateSelectedTerminalRefusalRetainsTheOnlyPhysicalSlotUntilExplicitClose(): Unit {
    let raw = SeamDuplex()
    let selected = SeamDuplex()
    let stop = CancellationSource()
    let fault = IOException(IOErrorKind.Busy, 0, nativeStatus: 16)
    selected.terminal.stop = { => throw fault }
    let clear = SeamCleartext({ => raw.duplex() })
    let selection = SeamChoosingAdapter({ _, _ =>
        stop.cancel()
        HttpAuthenticatedSelection.Http1(selected.duplex())
    })
    let client = HttpAdaptiveClient(HttpRoute(clear, adaptive: Some(selection)),
        policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    let request = Http1ClientRequest(HttpMethod("GET"))
    let failure = @AssertThrows[HttpProtocolAcquisitionFailure](
        client.request(seamOrigin, request, options: IOOptions(token: stop.token)))
    @Expect((failure.primary as IOException).getOrThrow().kind == IOErrorKind.Cancelled)
    failure.checkTransportRetirement()
    @Expect(refEq(@AssertThrows[IOException](failure.checkSecurityRetirement()), fault))
    @Expect(client.observationSnapshot().quarantined, 1)
    let unavailable = @AssertThrows[IOException](client.request("https://next.example.test/binary", request))
    @Expect(unavailable.kind == IOErrorKind.Busy && unavailable.transferred == 0)
    @Expect(clear.connects.load(), 1)
    @Expect(raw.terminal.aborts.load(), 1)
    @Expect(selected.terminal.aborts.load(), 1)
    selected.terminal.stop = { => () }
    client.close()
    @Expect(client.isClosed())
    @Expect(selected.terminal.aborts.load(), 2)
    @Expect(raw.terminal.aborts.load(), 1)
}

@When[test]
private class AdaptiveStopFence {
    let gate = Monitor()
    private var installed = false
    private var delivered = false
    var pool: ?HttpAdaptiveClient = None

    func waitForInstall(): Unit { synchronized(gate) { while (!installed) { gate.wait() } } }

    func run(clock: Clock, options: IOOptions, callback: () -> Unit): Unit {
        options.withStopNotifications(clock, { =>
            callback()
            synchronized(gate) { delivered = true; gate.notifyAll() }
        }, { =>
            synchronized(gate) {
                installed = true
                gate.notifyAll()
                while (!delivered) { gate.wait() }
            }
        })
    }
}

@When[test]
@Test
func adaptiveStopCallbackCannotCloseThePoolWhileItsSubscriberIsJoining(): Unit {
    let raw = SeamDuplex()
    let fence = AdaptiveStopFence()
    let rejected = AtomicInt64(0)
    let adaptive = SeamChoosingAdapter({ wire, options =>
        fence.run(wire.clock, options, { =>
            try { fence.pool.getOrThrow().close() }
            catch (_: IllegalStateException) { let _ = rejected.fetchAdd(1) }
        })
        HttpAuthenticatedSelection.Http1(wire)
    })
    let client = HttpAdaptiveClient(HttpRoute(SeamCleartext({ => raw.duplex() }), adaptive: Some(adaptive)))
    fence.pool = Some(client)
    let waiting = spawnScoped { => client.request(seamOrigin, Http1ClientRequest(HttpMethod("GET"))) }
    fence.waitForInstall()
    client.close()
    let failure = @AssertThrows[IOException](waiting.await())
    @Expect(failure.kind == IOErrorKind.Cancelled)
    @Expect(rejected.load(), 1)
    @Expect(raw.terminal.aborts.load(), 1)
    @Expect(client.isClosed())
}

@When[test]
@Test
func adaptiveH1TerminalCallbackCannotJoinTheResponseRetirementItOwns(): Unit {
    let raw = SeamDuplex(reply: "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
    let client = HttpAdaptiveClient(HttpRoute(SeamCleartext({ => raw.duplex() }), adaptive: Some(SeamAdaptive())))
    let response = match (client.request(seamOrigin, Http1ClientRequest(HttpMethod("GET")))) {
        case HttpAdaptiveResponse.Http1(message) => message
        case _ => throw IllegalStateException("wrong ALPN selection")
    }
    raw.terminal.stop = { =>
        let snapshot = client.observationSnapshot()
        @Expect(snapshot.draining, 1)
        @Expect(snapshot.reusable, 0)
        let _ = @AssertThrows[IllegalStateException](client.close())
    }
    response.close()
    @Expect(raw.terminal.aborts.load(), 1)
    @Expect(!client.isClosed())
    client.close()
    @Expect(client.isClosed())
}

@When[test]
@Test
func revokedAdaptiveH1CheckoutOutlivesTCPUntilTheApplicationReleasesIt(): Unit {
    let peer = SeamDuplex(reply: "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nold")
    let client = HttpAdaptiveClient(HttpRoute(SeamCleartext({ => peer.duplex() }), adaptive: Some(SeamAdaptive())))
    try {
        let response = match (client.request(seamOrigin, Http1ClientRequest(HttpMethod("GET")))) {
            case HttpAdaptiveResponse.Http1(message) => message
            case _ => throw IllegalStateException("expected an adaptive HTTP/1 response")
        }
        let receipt = client.retireGeneration(HttpPoolRetirementMode.SecurityReplacement)
        @Expect(peer.terminal.aborts.load(), 1)
        @Expect(!receipt.isRetired)
        let target = [0xffu8]
        let refused = @AssertThrows[IOException](response.body.read(target, options: IOOptions()))
        @Expect(refused.kind == IOErrorKind.Closed && refused.transferred == 0 && target[0] == 0xffu8)
        response.close()
        receipt.awaitRetired()
        @Expect(receipt.isRetired && peer.terminal.aborts.load() == 1)
    } finally { client.close() }
}

@When[test]
@Test
func failedIdleH1CloseWithConfirmedAbortReleasesTheChargeButNotTheFailure(): Unit {
    let before = SeamDuplex(reply: "HTTP/1.1 204 No Content\r\n\r\n")
    let after = SeamDuplex(reply: "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
    let attempt = AtomicInt64(0)
    let route = HttpRoute(SeamCleartext({ => if (attempt.fetchAdd(1) == 0) { before.duplex() } else { after.duplex() } }),
        adaptive: Some(SeamAdaptive()))
    let client = HttpAdaptiveClient(route,
        policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    let request = Http1ClientRequest(HttpMethod("GET"))
    let requestAt = { url: String =>
        match (client.request(url, request)) {
            case HttpAdaptiveResponse.Http1(response) => response
            case _ => throw IllegalStateException("expected HTTP/1.1")
        }
    }
    let original = IOException(IOErrorKind.TimedOut, 0, nativeStatus: 110)
    before.terminal.beforeClose = { => throw original }
    try {
        requestAt(seamOrigin).close()
        let next = "https://next.example.test/binary"
        @Expect(refEq(@AssertThrows[IOException](requestAt(next)), original))
        @Expect(attempt.load(), 1)
        @Expect(before.terminal.aborts.load(), 1)
        @Expect(client.observationSnapshot().quarantined, 0)
        let response = requestAt(next)
        @Expect(response.head.status, 201u16)
        response.close()
        @Expect(attempt.load(), 2)
    } finally { client.close() }
}

@When[test]
private class AdaptiveBlockingBodyPeer <: DirectReader {
    private let head = SeamReader("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n")
    private let fence: AdaptiveStopFence
    private let onStop: () -> Unit
    private var delivered = false

    init(fence: AdaptiveStopFence, onStop: () -> Unit) { this.fence = fence; this.onStop = onStop }
    public prop clock: Clock { get() { head.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        if (!delivered) { delivered = true; return head.read(destination, options: options) }
        fence.run(clock, options, onStop)
        options.checkActive(clock)
        throw IllegalStateException("blocked body did not receive its stop")
    }
}

@When[test]
@Test
func adaptiveH1BodyStopCallbackCannotJoinTheBorrowItIsStopping(): Unit {
    checkAdaptiveH1BodyStopReentry(callerStops: false)
}

@When[test]
@Test
func adaptiveH1CallerCancellationCallbackCannotJoinItsOwnNotification(): Unit {
    checkAdaptiveH1BodyStopReentry(callerStops: true)
}

@When[test]
private func checkAdaptiveH1BodyStopReentry(callerStops!: Bool): Unit {
    let fence = AdaptiveStopFence()
    let result = AtomicInt64(0)
    let terminal = SeamTerminal()
    let reader = AdaptiveBlockingBodyPeer(fence, { =>
        try { fence.pool.getOrThrow().close() }
        catch (_: IllegalStateException) { let _ = result.fetchAdd(1) }
    })
    let raw = SeamCleartext({ => HttpDuplex(reader, SeamWriter(), terminal) })
    let client = HttpAdaptiveClient(HttpRoute(raw, adaptive: Some(SeamAdaptive())))
    fence.pool = Some(client)
    let response = match (client.request(seamOrigin, Http1ClientRequest(HttpMethod("GET")))) {
        case HttpAdaptiveResponse.Http1(message) => message
        case _ => throw IllegalStateException("expected HTTP/1.1")
    }
    let stop = CancellationSource()
    let reading = spawnScoped {
        response.read(Array<Byte>(1, repeat: 0u8), options: IOOptions(token: stop.token))
    }
    fence.waitForInstall()
    if (callerStops) { stop.cancel() } else { response.abort() }
    let failure = @AssertThrows[IOException](reading.await())
    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
    @Expect(result.load(), 1)
    if (callerStops) { response.abort() }
    @Expect(terminal.aborts.load(), 1)
    @Expect(!client.isClosed())
    client.close()
}

@When[test]
private class NativeRetirementFence {
    private let gate = Monitor()
    private var entered = false
    private var released = false

    func check(): Unit {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
    }

    func waitForCheck(): Unit {
        synchronized(gate) { while (!entered) { gate.wait() } }
    }

    func release(): Unit {
        synchronized(gate) { released = true; gate.notifyAll() }
    }
}

@When[test]
private class RetirementCheckingAdaptive <: HttpAdaptiveSecuringAssembly {
    private let first: NativeRetirementFence
    init(first: NativeRetirementFence) { this.first = first }

    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        if (origin.host == "peer.example.test") { registerRetirementCheck(first.check) }
        HttpAuthenticatedSelection.Http1(wire)
    }
}

@When[test]
@Test
func adaptiveReplacementDoesNotDialWhileThePredecessorNativeReceiptIsPending(): Unit {
    let before = SeamDuplex(reply: "HTTP/1.1 204 No Content\r\n\r\n")
    let after = SeamDuplex(reply: "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
    let fence = NativeRetirementFence()
    let attempts = AtomicInt64(0)
    let dialer = SeamCleartext({ => if (attempts.fetchAdd(1) == 0) { before.duplex() } else { after.duplex() } })
    let client = HttpAdaptiveClient(HttpRoute(dialer, adaptive: Some(RetirementCheckingAdaptive(fence))),
        policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    let request = Http1ClientRequest(HttpMethod("GET"))
    let send = { url: String =>
        match (client.request(url, request)) {
            case HttpAdaptiveResponse.Http1(response) => response
            case _ => throw IllegalStateException("expected HTTP/1.1")
        }
    }
    try {
        send(seamOrigin).close()
        let replacement = spawnScoped { send("https://next.example.test/binary") }
        try {
            fence.waitForCheck()
            @Expect(before.terminal.aborts.load(), 1)
            @Expect(attempts.load(), 1)
            let denied = @AssertThrows[IOException](send("https://third.example.test/binary"))
            @Expect(denied.kind == IOErrorKind.Busy && denied.transferred == 0)
            @Expect(attempts.load(), 1)
        } finally { fence.release() }
        let successor = replacement.await()
        @Expect(successor.head.status, 201u16)
        successor.close()
        @Expect(attempts.load(), 2)
    } finally { client.close() }
}

@When[test]
private class AdaptiveGrantDetach <: Clock & WakeToken {
    private let time = SystemClock()
    private let gate = Monitor()
    private var installed = false
    private var entered = false
    private var released = false
    let failure = IllegalStateException("opening notification detach failed after grant")

    public func now(): MonotonicInstant { time.now() }
    public func scheduleWake(_: MonotonicInstant, onDue: () -> Unit): WakeToken {
        synchronized(gate) { installed = true; gate.notifyAll() }
        this
    }
    public func cancelWake(): Unit {
        synchronized(gate) {
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        throw failure
    }
    func awaitInstall(): Unit { synchronized(gate) { while (!installed) { gate.wait() } } }
    func awaitDetach(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }
    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
@Test
func adaptiveIdleH1RetiresWhenItsGrantedReuseCannotFinishNotificationDetach(): Unit {
    let peer = SeamDuplex(reply: "HTTP/1.1 204 No Content\r\n\r\n")
    let detach = AdaptiveGrantDetach()
    let raw = SeamCleartext({ => peer.duplex() }, clockValue: detach)
    let client = HttpAdaptiveClient(HttpRoute(raw, adaptive: Some(SeamAdaptive())),
        policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
    let request = Http1ClientRequest(HttpMethod("GET"))
    try {
        let oldest = match (client.request(seamOrigin, request)) {
            case HttpAdaptiveResponse.Http1(response) => response
            case _ => throw IllegalStateException("expected an adaptive HTTP/1 response")
        }
        let firstHead = peer.writer.bytes.toArray()
        let waiting = spawnScoped {
            @AssertThrows[IllegalStateException](client.request(seamOrigin, request,
                options: IOOptions(deadline: Some(detach.now() + 5 * Duration.second))))
        }
        detach.awaitInstall()
        oldest.close()
        detach.awaitDetach()
        let receipt = client.retireGeneration(HttpPoolRetirementMode.Graceful)
        @Expect(!receipt.isRetired && peer.terminal.aborts.load() == 0)
        detach.release()
        @Expect(refEq(waiting.await(), detach.failure))
        receipt.awaitRetired(options: IOOptions())
        @Expect(peer.terminal.aborts.load(), 1)
        @Expect(peer.writer.bytes.toArray() == firstHead && raw.connects.load() == 1)
    } finally {
        detach.release()
        client.close()
    }
}
