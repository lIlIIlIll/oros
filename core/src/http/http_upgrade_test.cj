/*
 * WebSocket URL projection and HTTP/1.1 takeover regression tests.
 *
 * Adapted from Wirestack `src/http/websocket_url_test.cj` and the upgrade
 * expectations of `src/http/websocket_handshake_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the URL case asserts the `ws→http` / `wss→https`
 * projection onto the existing `HttpOrigin` rather than a second URL type, and
 * the takeover cases drive `Http1ServerConnection.completeUpgrade` /
 * `completeConnect` over the scripted duplex fixture already used by
 * `connection_test.cj`.
 */

package oros.http

@When[test]
import oros.bytes.{ByteBuffer, ByteView}
@When[test]
import oros.concurrent.{CancellationToken, CancellationSource, spawnScoped}
@When[test]
import oros.io.{DirectBytesReader, DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
@When[test]
import oros.net.{NetworkStage, NetworkTimeoutPolicy}
@When[test]
import oros.testing.ManualClock
@When[test]
import oros.time.{Clock, ClockDomain, MonotonicInstant, SystemClock, WakeToken}
@When[test]
import std.core.Duration
@When[test]
import std.sync.{AtomicInt64, Monitor}
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/* ---- scripted duplex (same shape as connection_test.cj) ---- */

@When[test]
private class UpScriptedReader <: DirectReader {
    private let storage = ByteBuffer()
    private var consumed = 0
    var afterRead: () -> Unit = { => () }

    init(text: String) { storage.append(ByteView(text)) }

    func append(text: String): Unit { storage.append(ByteView(text)) }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { return 0 }
        let view = storage.view()
        if (consumed >= view.size) { return 0 }
        let want = min(destination.size, view.size - consumed)
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        afterRead()
        want
    }
}

@When[test]
private class UpRecordingWriter <: DirectWriter {
    private let storage = ByteBuffer()

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        storage.append(source)
        source.size
    }

    func text(): String { String.fromUtf8(storage.toArray()) }
}

/* A writer that accepts only `limit` bytes, for the short-write case. */
@When[test]
private class UpShortWriter <: DirectWriter {
    private var remaining: Int64

    init(limit: Int64) { this.remaining = limit }

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (remaining <= 0) { return 0 }
        let accepted = min(remaining, source.size)
        remaining -= accepted
        accepted
    }
}

@When[test]
private class UpTerminal <: DirectResource {
    var closeCalls = 0
    var abortCalls = 0
    var abortFailure: ?Exception = None
    var closeFailure: ?Exception = None

    public prop clock: Clock {
        get() { SystemClock() }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        closeCalls++
        if (let Some(failure) <- closeFailure) { throw failure }
    }

    public func abort(): Unit {
        abortCalls++
        if (let Some(failure) <- abortFailure) { throw failure }
    }

    public func isClosed(): Bool { closeCalls + abortCalls > 0 }
}

@When[test]
private class UpWire {
    let reader: UpScriptedReader
    let writer: UpRecordingWriter
    let terminal = UpTerminal()

    init(inbound: String) {
        reader = UpScriptedReader(inbound)
        writer = UpRecordingWriter()
    }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

@When[test]
private class UpClientAssembly <: HttpConnectionAssembly {
    private let wires: Array<UpWire>
    var calls: Int64 = 0
    init(wire: UpWire) { wires = [wire] }
    init(first: UpWire, second: UpWire) { wires = [first, second] }
    public prop clock: Clock { get() { wires[0].reader.clock } }
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        let index = calls
        calls++
        if (index >= wires.size) { throw IllegalStateException("unexpected extra dial") }
        wires[index].duplex()
    }
}

@When[test]
private class UpTunnelAdapter <: HttpTunnelSecuringAssembly {
    let time = SystemClock()
    var directCalls: Int64 = 0
    var tunnelCalls: Int64 = 0
    let afterConnect: (HttpDuplex, (() -> Unit) -> Unit, IOOptions) -> HttpDuplex
    init(afterConnect: (HttpDuplex, (() -> Unit) -> Unit, IOOptions) -> HttpDuplex) { this.afterConnect = afterConnect }
    public prop clock: Clock { get() { time } }
    public prop negotiatedProtocol: String { get() { "http/1.1" } }
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        directCalls++
        throw IllegalStateException("TLS assembly bypassed its proxy")
    }
    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        tunnelCalls++
        afterConnect(wire, registerRetirementCheck, options)
    }
}

@When[test]
private class UpUploadProxyAuthorization <: HttpProxyAuthorizationProvider {
    public func authorization(_: HttpProxyEndpoint, origin: HttpOrigin): ?String {
        if (origin.requestTarget == "/upload") { Some("Basic only-for-upload") } else { None<String> }
    }
}

@When[test]
private func proxyFixtureRoute(dial: UpClientAssembly, adapter: UpTunnelAdapter): HttpRoute {
    HttpRoute(dial, secure: Some(adapter), proxy: Some(HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080))))
}

@When[test]
private func oneTunnelClient(route: HttpRoute): HttpClient {
    HttpClient(route, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1,
        maximumIdleConnections: 1, maximumWaiters: 0)))
}

@When[test]
@Test
class WebSocketUrlProjectionTest {
    @TestCase
    func schemesRetainAuthorityTargetsAndExplicitPorts(): Unit {
        let ws = WebSocketUrl.parse("ws://Example.Test:8080/chat?room=1")
        @Expect(ws.scheme, "ws")
        @Expect(ws.host, "example.test")
        @Expect(ws.port, 8080)
        @Expect(ws.explicitPort)
        @Expect(ws.authority, "example.test:8080")
        @Expect(ws.requestTarget, "/chat?room=1")
        @Expect(ws.toString(), "ws://example.test:8080/chat?room=1")
        @Expect(ws.toOrigin().port, 8080)

        let wss = WebSocketUrl.parse("wss://example.test/")
        @Expect(wss.scheme, "wss")
        @Expect(wss.port, 443)
        @Expect(!wss.explicitPort)
        @Expect(wss.requestTarget, "/")
        @Expect(wss.toOrigin().isSecure)

        let wsDefault = WebSocketUrl.parse("ws://example.test")
        @Expect(wsDefault.port, 80)
        @Expect(wsDefault.requestTarget, "/")

        let ipv6 = WebSocketUrl.parse("wss://[2001:db8::1]:8443/stream")
        @Expect(ipv6.host, "2001:db8::1")
        @Expect(ipv6.port, 8443)
        @Expect(ipv6.authority, "[2001:db8::1]:8443")
    }

    @TestCase
    func rejectsUnsafeAuthorityTargetAndUnsupportedSchemes(): Unit {
        for (value in [
            "",
            "http://example.test/",
            "HTTPS://example.test/",
            "wss://",
            "wss://user:secret@example.test/",
            "wss://example.test/chat#fragment",
            "wss://example.test\\chat",
            "wss://example.test:0/",
            "wss://example.test:/",
            "wss://exa mple.test/",
            "wss://example.test/\u{00e9}",
            "wss://exa\u{0000}mple.test/"
        ]) {
            @AssertThrows[HttpAssemblyException](WebSocketUrl.parse(value))
        }
    }

    @TestCase
    func rawAuthorityIsPreservedAndNeverFolded(): Unit {
        /*
         * A projection that rewrote the authority would accept these. The
         * shared origin validator sees the raw spelling and refuses it.
         */
        for (value in [
            "wss://example.test..evil.test/",
            "wss://.example.test/",
            "wss://-example.test/",
            "wss://example.test./",
            "wss://[2001:db8::1/",
            "wss://example.test:99999/"
        ]) {
            @AssertThrows[HttpAssemblyException](WebSocketUrl.parse(value))
        }
    }

    @TestCase
    func enforcesOriginalByteBoundAndOrdinaryHttpStillRejectsWebSocketSchemes(): Unit {
        let long = "ws://example.test/" + String.fromUtf8(Array<Byte>(8192, repeat: b'a'))
        @AssertThrows[HttpAssemblyException](WebSocketUrl.parse(long))

        for (value in ["ws://example.test/", "wss://example.test/"]) {
            @AssertThrows[HttpAssemblyException](HttpOrigin.parse(value))
        }
    }
}

@When[test]
@Test
class Http1TakeoverTest {
    @TestCase
    func upgradeDetachesOnlyAfterTheSwitchResponseIsWritten(): Unit {
        let wire = UpWire("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\nFIRSTFRAME")
        let connection = Http1ServerConnection(wire.duplex(),
            ownership: Http1ConnectionOwnership.Borrowed)
        let request = connection.nextRequest().getOrThrow()
        @Expect(isUpgradeHead(request.head))
        @Expect(upgradeProtocolOf(request.head.headers), Some("websocket"))

        let upgraded = connection.completeUpgrade()
        @Expect(wire.writer.text().startsWith("HTTP/1.1 101 Switching Protocols\r\n"))
        @Expect(wire.writer.text().contains("Upgrade: websocket\r\n"))
        @Expect(wire.writer.text().contains("Connection: Upgrade\r\n"))
        /* The head parser's remainder is the new protocol's first bytes. */
        @Expect(String.fromUtf8(upgraded.prefetched.toArray()), "FIRSTFRAME")

        /* The prefetched bytes arrive exactly once, before any transport read. */
        let buffer = Array<Byte>(32, repeat: 0u8)
        let count = upgraded.reader.read(buffer, options: IOOptions())
        @Expect(String.fromUtf8(Array<Byte>(count, { index => buffer[index] })), "FIRSTFRAME")
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 0)

        /* HTTP is over on this connection, permanently. */
        @Expect(connection.isDetached)
        @AssertThrows[IllegalStateException](connection.nextRequest())
        /* The old owner's cleanup must not terminate the new owner's duplex. */
        connection.close(options: IOOptions())
        connection.abort()
        @Expect(wire.terminal.abortCalls + wire.terminal.closeCalls, 0)
    }

    @TestCase
    func upgradeRefusesNonUpgradeRequestAndAnUnfinishedBody(): Unit {
        let plain = UpWire("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let plainConnection = Http1ServerConnection(plain.duplex(),
            ownership: Http1ConnectionOwnership.Borrowed)
        let plainRequest = plainConnection.nextRequest().getOrThrow()
        @Expect(!isUpgradeHead(plainRequest.head))
        @Expect(upgradeProtocolOf(plainRequest.head.headers).isNone())
        @AssertThrows[HttpAssemblyException](plainConnection.completeUpgrade())
        @Expect(!plainConnection.isDetached)
        plainConnection.close(options: IOOptions())
    }

    @TestCase
    func shortSwitchWriteRetiresTheConnectionAndReturnsNoDuplex(): Unit {
        let reader = UpScriptedReader("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\nFIRSTFRAME")
        let writer = UpShortWriter(10)
        let terminal = UpTerminal()
        let connection = Http1ServerConnection(HttpDuplex(reader, writer, terminal),
            ownership: Http1ConnectionOwnership.Owned)
        let _ = connection.nextRequest().getOrThrow()
        @AssertThrows[IOException](connection.completeUpgrade())
        @Expect(!connection.isDetached)
        /* The failure is authoritative and the owned duplex was retired once. */
        @Expect(terminal.abortCalls, 1)
        @Expect(terminal.closeCalls, 0)
        /* A failed switch leaves an ordinary closed connection: no request follows. */
        @Expect(connection.nextRequest().isNone())
    }

    @TestCase
    func connectEstablishesATunnelAndNeverReusesHttp(): Unit {
        let wire = UpWire("CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\nTUNNEL")
        let connection = Http1ServerConnection(wire.duplex(),
            ownership: Http1ConnectionOwnership.Borrowed)
        let request = connection.nextRequest().getOrThrow()
        @Expect(isConnectHead(request.head))
        @Expect(!isUpgradeHead(request.head))

        let tunnel = connection.completeConnect()
        @Expect(wire.writer.text().startsWith("HTTP/1.1 200 Connection Established\r\n"))
        @Expect(String.fromUtf8(tunnel.prefetched.toArray()), "TUNNEL")
        @Expect(connection.isDetached)
        @AssertThrows[IllegalStateException](connection.nextRequest())
        @AssertThrows[IllegalStateException](connection.sendResponse(
            Http1ServerResponse(200, reason: "OK")))
    }

    @TestCase
    func non2xxConnectAnswerKeepsTheConnectionInHttp(): Unit {
        let wire = UpWire("CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
        let connection = Http1ServerConnection(wire.duplex(),
            ownership: Http1ConnectionOwnership.Borrowed)
        let request = connection.nextRequest().getOrThrow()
        /* Framing fields come from the body, so no explicit Content-Length here. */
        let refused = connection.sendResponse(Http1ServerResponse(403, reason: "Forbidden"))
        match (refused) {
            case Http1Release.Reusable => @Expect(true)
            case Http1Release.Discarded => @Expect(false)
        }
        @Expect(!connection.isDetached)
        @Expect(wire.writer.text().startsWith("HTTP/1.1 403 Forbidden\r\n"))
        /* A parsed CONNECT request is not a tunnel until the 2xx answer. */
        @Expect(isConnectHead(request.head))
        connection.close(options: IOOptions())
    }

    @TestCase
    func connectTakeoverRefusesAPlainRequest(): Unit {
        let wire = UpWire("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
        let connection = Http1ServerConnection(wire.duplex(),
            ownership: Http1ConnectionOwnership.Borrowed)
        let _ = connection.nextRequest().getOrThrow()
        @AssertThrows[HttpAssemblyException](connection.completeConnect())
        @Expect(!connection.isDetached)
        connection.close(options: IOOptions())
    }
}

@When[test]
@Test
class Http1ConnectTakeoverTest {
    @TestCase
    func successfulConnectPreservesOrderedInterimHeadsAndReturnsEveryTunnelByteOnce(): Unit {
        let origin = HttpOrigin.parse("https://[2001:db8::1]/not-the-target?q=ignored")
        for (status in ["200 Connection Established", "204 No Content"]) {
            let wire = UpWire("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\n\r\n" +
                "HTTP/1.1 ${status}\r\n\r\nTUNNEL")
            let fields = HttpHeaders.builder()
            fields.add("Proxy-Authorization", "Basic wrong")
            fields.add("X-Tunnel", "fixture")
            let connected = connectHttp1(wire.duplex(), origin, headers: fields.build(), authorization: Some("Basic test-only"))
            let tunnel = match (connected) {
                case Http1ConnectResult.Connected(head, tunnel, interim) =>
                    @Expect(head.status, if (status.startsWith("200")) { 200u16 } else { 204u16 })
                    @Assert(interim.size, 2)
                    @Expect(interim[0].status, 100u16)
                    @Expect(interim[1].status, 103u16)
                    tunnel
                case Http1ConnectResult.Refused(_) => throw IllegalStateException("valid CONNECT was not detached")
            }
            @Expect(wire.writer.text(), "CONNECT [2001:db8::1]:443 HTTP/1.1\r\nHost: [2001:db8::1]:443\r\n" +
                "X-Tunnel: fixture\r\nProxy-Authorization: Basic test-only\r\n\r\n")
            let stopped = CancellationSource()
            stopped.cancel()
            let buffer = Array<Byte>(6, repeat: 0u8)
            let cancelled = @AssertThrows[IOException](tunnel.reader.read(buffer, options: IOOptions(token: stopped.token)))
            @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Expect(buffer, Array<Byte>(6, repeat: 0u8))
            @Expect(tunnel.reader.read(buffer, options: IOOptions()), 6)
            @Expect(String.fromUtf8(buffer), "TUNNEL")
            wire.reader.append("AFTER!")
            @Expect(tunnel.reader.read(buffer, options: IOOptions()), 6)
            @Expect(String.fromUtf8(buffer), "AFTER!")
            @Expect(tunnel.reader.read(buffer, options: IOOptions()), 0)
            @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 0)
            tunnel.close()
            @Expect(wire.terminal.closeCalls, 1)
        }
    }

    @TestCase
    func refusedConnectRetainsTheReadableResponseAndDoesNotReuseItsTransport(): Unit {
        let endpoint = HttpOrigin.parse("https://example.test:9443/")
        let wire = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" +
            "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\ndenied")
        let refused = match (connectHttp1(wire.duplex(), endpoint)) {
            case Http1ConnectResult.Refused(response) => response
            case Http1ConnectResult.Connected(_, _, _) => throw IllegalStateException("407 was treated as a tunnel")
        }
        @Expect(refused.head.status, 407u16)
        let prior = refused.interim
        @Expect(prior[0].status, 103u16)
        prior[0] = refused.head
        @Expect(refused.interim[0].status, 103u16)
        let bytes = Array<Byte>(6, repeat: 0u8)
        @Expect(refused.read(bytes), 6)
        @Expect(String.fromUtf8(bytes), "denied")
        @Expect(refused.read(bytes), 0)
        @Expect(refused.release() == Http1Release.Discarded)
        @Expect(wire.writer.text(), "CONNECT example.test:9443 HTTP/1.1\r\nHost: example.test:9443\r\n\r\n")
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 1)
    }

    @TestCase
    func invalidConnectDoesNotExportADuplexAndPreservesAbortFailureSeparately(): Unit {
        let target = HttpOrigin.parse("https://example.test/")
        let bad = UpWire("HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\nSECRET")
        let _ = @AssertThrows[Http1FramingException](connectHttp1(bad.duplex(), target))
        @Expect(bad.terminal.abortCalls, 1)
        let interim = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" * 17 + "HTTP/1.1 200 Connection Established\r\n\r\nTAIL")
        let _ = @AssertThrows[Http1ParseException](connectHttp1(interim.duplex(), target))
        @Expect(interim.terminal.abortCalls, 1)
        let wrongSwitch = UpWire("HTTP/1.1 101 Switching Protocols\r\n\r\nUNREAD")
        let failedAbort = IOException(IOErrorKind.Other, 0)
        wrongSwitch.terminal.abortFailure = Some(failedAbort)
        let failure = @AssertThrows[Http1ExchangeRetirementFailure](connectHttp1(wrongSwitch.duplex(), target))
        let original = (failure.primary as HttpAssemblyException).getOrThrow()
        @Expect(original.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
        let secondary = @AssertThrows[IOException](failure.rethrowRetirement())
        @Expect(refEq(secondary, failedAbort))
        @Expect(wrongSwitch.terminal.abortCalls, 1)
    }

    @TestCase
    func closedOrAbortedTunnelCannotPublishAnUnreadPrefix(): Unit {
        let origin = HttpOrigin.parse("https://example.test/")
        for (abort in [false, true]) {
            let wire = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" * 16 + "HTTP/1.1 200 Connection Established\r\n\r\nxyz")
            let result = connectHttp1(wire.duplex(), origin)
            let tunnel = match (result) {
                case Http1ConnectResult.Connected(_, tunnel, interim) =>
                    @Expect(interim.size, 16)
                    tunnel
                case Http1ConnectResult.Refused(_) => throw IllegalStateException("sixteen interim heads must be accepted")
            }
            if (abort) { tunnel.abort() } else { tunnel.close() }
            let untouched = Array<Byte>(3, repeat: 0u8)
            let closed = @AssertThrows[IOException](tunnel.reader.read(untouched, options: IOOptions()))
            @Expect(closed.kind == IOErrorKind.Closed && closed.transferred == 0)
            @Expect(untouched, [0u8, 0u8, 0u8])
            @Expect(wire.terminal.closeCalls, if (abort) { 0 } else { 1 })
            @Expect(wire.terminal.abortCalls, if (abort) { 1 } else { 0 })
        }
    }

    @TestCase
    func stopWhileTheFinalHeadArrivesCannotPublishAResponseOrTunnel(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let request = Http1ClientRequest(HttpMethod("GET"))
        for (mode in 0..3) {
            let wire = UpWire("HTTP/1.1 200 OK\r\n\r\nhidden")
            let stop = CancellationSource()
            let options = IOOptions(token: stop.token)
            wire.reader.afterRead = { => stop.cancel() }
            match (mode) {
                case 0 =>
                    let connection = HttpClientConnection(origin, wire.duplex())
                    let failure = @AssertThrows[IOException](connection.sendRequest(request, options: options))
                    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                    @Expect(!connection.isReusable)
                case 1 =>
                    let assembly = UpClientAssembly(wire)
                    let client = HttpClient(HttpRoute(assembly), poolPolicy: Some(Http1PoolPolicy()))
                    try {
                        let failure = @AssertThrows[IOException](client.request("http://example.test/", request, options: options))
                        @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
                        let pool = client.observationSnapshot()
                        @Expect(pool.leasedConnections + pool.idleConnections + pool.connectingConnections, 0)
                        @Expect(assembly.calls, 1)
                    } finally { client.close() }
                case _ =>
                    let failure = @AssertThrows[IOException](connectHttp1(wire.duplex(), origin, options: options))
                    @Expect(failure.kind == IOErrorKind.Cancelled && failure.transferred == 0)
            }
            @Expect(wire.terminal.abortCalls, 1)
        }
    }
}

@When[test]
@Test
class Http1GenericUpgradeClientTest {
    private func upgradeRequest(connection: String, upgrade: String): Http1ClientRequest {
        let fields = HttpHeaders.builder()
        fields.add("Connection", connection)
        fields.add("Upgrade", upgrade)
        Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
    }

    @TestCase
    func matching101TransfersOneOfferedTokenAndRetainsThePrefixOnce(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: WebSocket\r\n\r\nxyz")
        let origin = HttpOrigin.parse("http://example.test/chat")
        let request = upgradeRequest("keep-alive, Upgrade", "other/1, WebSocket")
        let upgraded = match (upgradeHttp1(wire.duplex(), origin, request: request)) {
            case Http1UpgradeResult.Upgraded(head, protocol, tunnel, interim) =>
                @Expect(head.status, 101u16)
                @Expect(protocol, "WebSocket")
                @Expect(interim.size, 0)
                tunnel
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("a matching 101 must transfer the duplex")
        }
        @Expect(wire.writer.text(), "GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: keep-alive, Upgrade\r\nUpgrade: other/1, WebSocket\r\n\r\n")
        let buffer = Array<Byte>(8, repeat: 0u8)
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 3)
        @Expect(String.fromUtf8(Array<Byte>(3, { index => buffer[index] })), "xyz")
        wire.reader.append("later")
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 5)
        @Expect(String.fromUtf8(Array<Byte>(5, { index => buffer[index] })), "later")
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 0)
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 0)
        upgraded.close()
        @Expect(wire.terminal.closeCalls, 1)
    }

    @TestCase
    func multipleUpgradeFieldsOfferEveryToken(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: upgrade\r\n" +
            "Upgrade: fallback\r\n\r\n")
        let fields = HttpHeaders.builder()
        fields.add("Connection", "Upgrade")
        fields.add("Upgrade", "other/1")
        fields.add("Upgrade", " fallback ")
        let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
        let protocol = match (upgradeHttp1(wire.duplex(), HttpOrigin.parse("http://example.test/"),
            request: request)) {
            case Http1UpgradeResult.Upgraded(_, name, tunnel, _) =>
                tunnel.close()
                name
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("both fields were offered")
        }
        @Expect(protocol.trimAscii(), "fallback")
    }

    @TestCase
    func responseProtocolMatchingIsCaseInsensitive(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: UPGRADE\r\n" +
            "Upgrade: WEBSOCKET\r\n\r\n")
        let request = upgradeRequest("Upgrade", "websocket")
        match (upgradeHttp1(wire.duplex(), HttpOrigin.parse("http://example.test/"), request: request)) {
            case Http1UpgradeResult.Upgraded(_, protocol, tunnel, _) =>
                @Expect(protocol, "WEBSOCKET")
                tunnel.close()
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("case must not matter")
        }
    }

    @TestCase
    func interimResponsesAreOrderedAndCappedAtSixteen(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let sixteen = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" * 16 +
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let request = upgradeRequest("Upgrade", "review/1")
        match (upgradeHttp1(sixteen.duplex(), origin, request: request)) {
            case Http1UpgradeResult.Upgraded(_, _, tunnel, interim) =>
                @Assert(interim.size, 16)
                for (head in interim) { @Expect(head.status, 103u16) }
                tunnel.close()
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("sixteen interim heads are allowed")
        }
        let seventeen = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" * 17 +
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let _ = @AssertThrows[Http1ParseException](upgradeHttp1(seventeen.duplex(), origin,
            request: upgradeRequest("Upgrade", "review/1")))
        @Expect(seventeen.terminal.abortCalls, 1)
        @Expect(seventeen.terminal.closeCalls, 0)
    }

    @TestCase
    func wrongInvalidOrMissingConfirmationAbortsOnceAndExportsNoDuplex(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let request = upgradeRequest("Upgrade", "websocket")
        let cases = [
            /* Upgrade names a protocol that was not offered. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: other\r\n\r\n",
            /* Two Upgrade fields: the response must name exactly one. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nUpgrade: websocket\r\n\r\n",
            /* No Upgrade field at all. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n\r\n",
            /* Connection does not confirm the switch. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: close\r\nUpgrade: websocket\r\n\r\n",
            /* A malformed protocol name. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: web socket\r\n\r\n",
            /* A protocol that only appears as a prefix. */
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket/1\r\n\r\n"
        ]
        for (inbound in cases) {
            let wire = UpWire(inbound)
            let failure = @AssertThrows[HttpAssemblyException](upgradeHttp1(wire.duplex(), origin,
                request: request))
            @Expect(failure.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
            @Expect(wire.terminal.abortCalls, 1)
            @Expect(wire.terminal.closeCalls, 0)
        }
    }

    @TestCase
    func a101WithBodyFramingFailsBeforeAnyDuplexIsExported(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        for (field in ["Content-Length: 3", "Transfer-Encoding: chunked"]) {
            let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
                "Upgrade: websocket\r\n${field}\r\n\r\nabc")
            let _ = @AssertThrows[Http1FramingException](upgradeHttp1(wire.duplex(), origin,
                request: upgradeRequest("Upgrade", "websocket")))
            @Expect(wire.terminal.abortCalls, 1)
            @Expect(wire.terminal.closeCalls, 0)
        }
    }

    @TestCase
    func cleanupFailureNeverReplacesTheProtocolRefusal(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: other\r\n\r\n")
        let failedAbort = IOException(IOErrorKind.Other, 0)
        wire.terminal.abortFailure = Some(failedAbort)
        let failure = @AssertThrows[Http1ExchangeRetirementFailure](upgradeHttp1(wire.duplex(),
            HttpOrigin.parse("http://example.test/"), request: upgradeRequest("Upgrade", "websocket")))
        let primary = (failure.primary as HttpAssemblyException).getOrThrow()
        @Expect(primary.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
        @Expect(refEq(@AssertThrows[IOException](failure.rethrowRetirement()), failedAbort))
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func localRequestRefusalsWriteNothingAndAbortOnce(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let noConnection = HttpHeaders.builder()
        noConnection.add("Upgrade", "websocket")
        let noOffer = HttpHeaders.builder()
        noOffer.add("Connection", "Upgrade")
        let malformed = HttpHeaders.builder()
        malformed.add("Connection", "Upgrade")
        malformed.add("Upgrade", "web socket")
        let bodies = [Http1ClientRequest(HttpMethod("CONNECT"), headers: upgradeRequest("Upgrade", "websocket").headers),
            Http1ClientRequest(HttpMethod("GET"), headers: noConnection.build()),
            Http1ClientRequest(HttpMethod("GET"), headers: noOffer.build()),
            Http1ClientRequest(HttpMethod("GET"), headers: malformed.build()),
            Http1ClientRequest(HttpMethod("POST"), headers: upgradeRequest("Upgrade", "websocket").headers,
                body: Some(Http1MessageBody.bytes(ByteView("x"))))]
        for (request in bodies) {
            let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
            let failure = @AssertThrows[HttpAssemblyException](upgradeHttp1(wire.duplex(), origin,
                request: request))
            @Expect(failure.code == HttpAssemblyErrorCode.UnsupportedUpgrade ||
                failure.code == HttpAssemblyErrorCode.ReservedHeader)
            @Expect(wire.writer.text(), "")
            @Expect(wire.terminal.abortCalls, 1)
            @Expect(wire.terminal.closeCalls, 0)
        }
    }

    @TestCase
    func refusalKeepsTheReadableResponseAndRetiresOnce(): Unit {
        let wire = UpWire("HTTP/1.1 103 Early Hints\r\n\r\n" +
            "HTTP/1.1 400 Bad Request\r\nContent-Length: 6\r\n\r\ndenied")
        let request = upgradeRequest("Upgrade", "websocket")
        let response = match (upgradeHttp1(wire.duplex(), HttpOrigin.parse("http://example.test/"),
            request: request)) {
            case Http1UpgradeResult.Refused(value) => value
            case Http1UpgradeResult.Upgraded(_, _, _, _) => throw IllegalStateException("400 is not a switch")
        }
        @Expect(response.head.status, 400u16)
        @Expect(response.interim.size, 1)
        let buffer = Array<Byte>(6, repeat: 0u8)
        @Expect(response.read(buffer), 6)
        @Expect(String.fromUtf8(buffer), "denied")
        @Expect(response.release() == Http1Release.Discarded)
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 1)
    }

    @TestCase
    func closeAfterTransferNeverTerminatesTheNewOwnersDuplex(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\nfirst")
        let connection = HttpClientConnection(HttpOrigin.parse("http://example.test/"), wire.duplex())
        let request = upgradeRequest("Upgrade", "review/1")
        let tunnel = match (connection.upgradeOwned(HttpOrigin.parse("http://example.test/"), request,
            IOOptions())) {
            case Http1UpgradeResult.Upgraded(_, protocol, value, _) =>
                @Expect(protocol, "review/1")
                value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        @Expect(connection.isUpgraded)
        /* HTTP is over on this connection even though the socket is alive. */
        @AssertThrows[IllegalStateException](connection.sendRequest(Http1ClientRequest(HttpMethod("GET"))))
        /* The old owner's terminal paths must not abort or close the duplex. */
        connection.close()
        connection.discard()
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 0)
        let buffer = Array<Byte>(5, repeat: 0u8)
        @Expect(tunnel.reader.read(buffer, options: IOOptions()), 5)
        @Expect(String.fromUtf8(buffer), "first")
        tunnel.close()
        @Expect(wire.terminal.closeCalls, 1)
        @Expect(wire.terminal.abortCalls, 0)
    }

    @TestCase
    func ordinaryRequestStillRejectsA101AndConnectCannotSwitch(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let ordinary = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
        let connection = HttpClientConnection(origin, ordinary.duplex())
        let failure = @AssertThrows[HttpAssemblyException](
            connection.sendRequest(Http1ClientRequest(HttpMethod("GET"))))
        @Expect(failure.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
        @Expect(ordinary.terminal.abortCalls, 1)

        let tunnel = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
        let refused = @AssertThrows[HttpAssemblyException](
            connectHttp1(tunnel.duplex(), HttpOrigin.parse("https://example.test/")))
        @Expect(refused.code == HttpAssemblyErrorCode.UnsupportedUpgrade)
        @Expect(tunnel.terminal.abortCalls, 1)
    }
}

@When[test]
@Test
class Http1ProxyTunnelRetirementTest {
    @TestCase
    func omittedProxyPlanCannotFallBackToEitherDialer(): Unit {
        let raw = UpClientAssembly(UpWire(""))
        let adapter = UpTunnelAdapter({ wire, _, _ => wire })
        let route = proxyFixtureRoute(raw, adapter)
        for (url in ["http://origin.example.test/", "https://origin.example.test/"]) {
            let _ = @AssertThrows[IllegalStateException](route.assembleForRequest(HttpOrigin.parse(url), IOOptions(), None))
        }
        @Expect(raw.calls + adapter.directCalls + adapter.tunnelCalls, 0)
    }

    @TestCase
    func proxyRefusalRetainsStatusEvenWithTruncatedBodyAndUnconfirmedRawAbort(): Unit {
        let wire = UpWire("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 6\r\n\r\nx")
        let raw = UpClientAssembly(wire)
        let adapter = UpTunnelAdapter({ wire, _, _ => wire })
        let retirement = IOException(IOErrorKind.Faulted, 0)
        wire.terminal.abortFailure = Some(retirement)
        let client = oneTunnelClient(proxyFixtureRoute(raw, adapter))
        let req = Http1ClientRequest(HttpMethod("GET"))
        let refused = @AssertThrows[HttpProxyConnectException](client.request("https://origin.example.test/x", req))
        @Expect(refused.status, 407u16)
        @Expect(refused.reason, "Proxy Authentication Required")
        let _ = @AssertThrows[Http1TruncatedMessage](refused.checkCleanup())
        @Expect(adapter.tunnelCalls + adapter.directCalls, 0)
        @Expect(client.observationSnapshot().drainingConnections, 1)
        let _ = @AssertThrows[HttpAssemblyException](client.request("https://origin.example.test/y", req))
        @Expect(raw.calls, 1)
        @Expect(refEq(@AssertThrows[IOException](client.close()), retirement))
    }

    @TestCase
    func physicalSocketAbortAloneDoesNotClearAFailedSecurityRetirement(): Unit {
        let wire = UpWire("HTTP/1.1 200 Connection Established\r\n\r\n")
        let raw = UpClientAssembly(wire)
        let primary = IllegalStateException("security handshake failed")
        let retirement = IOException(IOErrorKind.Faulted, 0)
        let adapter = UpTunnelAdapter({ _, register, _ =>
            register({ => throw retirement })
            throw primary
        })
        let client = oneTunnelClient(proxyFixtureRoute(raw, adapter))
        let req = Http1ClientRequest(HttpMethod("GET"))
        let failure = @AssertThrows[IllegalStateException](client.request("https://origin.example.test/x", req))
        @Expect(refEq(failure, primary))
        @Expect(wire.terminal.abortCalls, 1)
        @Expect(adapter.tunnelCalls, 1)
        @Expect(client.observationSnapshot().drainingConnections, 1)
        let _ = @AssertThrows[HttpAssemblyException](client.request("https://origin.example.test/y", req))
        @Expect(raw.calls, 1)
        @Expect(refEq(@AssertThrows[IOException](client.close()), retirement))
    }

    @TestCase
    func failedBodyOpenRetiresAuthenticatedProxyTunnelBeforeAnonymousSameOriginRequest(): Unit {
        for (configured in [false, true]) {
            let first = UpWire("HTTP/1.1 200 Connection Established\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")
            let second = UpWire("HTTP/1.1 200 Connection Established\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")
            let assembly = UpClientAssembly(first, second)
            let adapter = UpTunnelAdapter({ secured, _, _ => secured })
            let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080),
                authorizationProvider: Some(UpUploadProxyAuthorization()))
            let route = HttpRoute(assembly, secure: Some(adapter), proxy: Some(proxy))
            let client = if (configured) { oneTunnelClient(route) } else { HttpClient(route) }
            let primary = IllegalStateException("body source rejected before the request head")
            let body = Http1MessageBody(Some(1), { => throw primary })
            try {
                let failure = @AssertThrows[IllegalStateException](client.request("https://origin.example.test/upload",
                    Http1ClientRequest(HttpMethod("POST"), body: Some(body))))
                @Expect(refEq(failure, primary))
                @Expect(client.observationSnapshot().idleConnections, 0)
                @Expect(first.terminal.closeCalls + first.terminal.abortCalls, 1)
                @Expect(first.writer.text().contains("Proxy-Authorization: Basic only-for-upload\r\n"))
                @Expect(!first.writer.text().contains("POST /upload"))
                let response = client.request("https://origin.example.test/anonymous", Http1ClientRequest(HttpMethod("GET")))
                @Expect(response.head.status, 204u16)
                let _ = response.release()
                @Expect(assembly.calls, 2)
                @Expect(adapter.tunnelCalls, 2)
                @Expect(second.writer.text().contains("GET /anonymous HTTP/1.1\r\n"))
                @Expect(!second.writer.text().contains("Proxy-Authorization"))
            } finally { client.close() }
        }
    }

    @TestCase
    func cancellationAfterTheSecureAssemblerReturnsStopsBeforeAnyApplicationRequest(): Unit {
        let wire = UpWire("HTTP/1.1 200 Connection Established\r\n\r\n")
        let raw = UpClientAssembly(wire)
        let stop = CancellationSource()
        let adapter = UpTunnelAdapter({ secured, _, _ => stop.cancel(); secured })
        let client = oneTunnelClient(proxyFixtureRoute(raw, adapter))
        try {
            let cancelled = @AssertThrows[IOException](client.request("https://origin.example.test/x",
                Http1ClientRequest(HttpMethod("GET")), options: IOOptions(token: stop.token)))
            @Expect(cancelled.kind == IOErrorKind.Cancelled && cancelled.transferred == 0)
            @Expect(!wire.writer.text().contains("GET /x "))
            @Expect(wire.terminal.abortCalls, 1)
            @Expect(adapter.tunnelCalls, 1)
            let counts = client.observationSnapshot()
            @Expect(counts.connectingConnections + counts.leasedConnections + counts.drainingConnections, 0)
        } finally { client.close() }
    }
}

/* ---- declared-empty body probe: bounded, ordered, zero-payload ---- */

/* A source that never returns until the caller's stop is delivered, so an
 * unbounded probe would hang instead of honouring cancellation. */
@When[test]
private class UpHangingBodyReader <: DirectReader {
    private let time = ManualClock()
    private let gate = Monitor()
    var opened = false
    var readCalls: Int64 = 0
    private var stop: ?CancellationToken = None

    public prop clock: Clock { get() { time } }

    init(options: IOOptions) { stop = Some(options.token) }

    func awaitRead(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (readCalls == 0 && waited < 1000) {
                gate.wait(timeout: Duration.millisecond)
                waited++
            }
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        synchronized(gate) {
            readCalls++
            gate.notifyAll()
            while (true) {
                options.checkActive(time)
                if (let Some(token) <- stop && token.isCancellationRequested) {
                    throw IOException(IOErrorKind.Cancelled, 0)
                }
                gate.wait(timeout: Duration.millisecond)
            }
        }
        0
    }
}

@When[test]
@Test
class Http1UpgradeBodyProbeTest {
    @TestCase
    func aStopEndsADeclaredEmptyBodyThatNeverReturnsAndReportsZeroPayload(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let stop = CancellationSource()
        let body = UpHangingBodyReader(IOOptions(token: stop.token))
        let request = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(),
            body: Some(Http1MessageBody(Some(0), { => body })))
        /* The probe is reached only after the head would be written; cancel
         * while it is parked in the private read. */
        let readerWire = wire
        let origin = HttpOrigin.parse("http://example.test/")
        let connection = HttpClientConnection(origin, readerWire.duplex())
        let failure = Array<Option<IOException>>(1, repeat: None<IOException>)
        let parked = spawnScoped {
            failure[0] = try { let _ = connection.upgradeOwned(origin, request,
                IOOptions(token: stop.token)); None<IOException> }
            catch (error: IOException) { Some(error) }
        }
        /* Wait for the private read to be admitted, then stop. */
        body.awaitRead()
        stop.cancel()
        parked.await()
        let stopped = failure[0].getOrThrow()
        /* A stopped body reports no HTTP payload progress of its own. */
        @Expect(stopped.kind, IOErrorKind.Cancelled)
        @Expect(stopped.transferred, 0)
        @Expect(readerWire.terminal.abortCalls, 1)
    }

    @TestCase
    func aForeignWriterClockNeverOpensTheSuppliedBody(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let readerClock = ManualClock()
        let writerClock = ManualClock()
        let opens = AtomicInt64(0)
        let body = Http1MessageBody(Some(0), { => opens.fetchAdd(1); DirectBytesReader(ByteView("")) })
        let request = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(), body: Some(body))
        let writer = UpPlainClockWriter(writerClock)
        let terminal = UpTerminal()
        let duplex = HttpDuplex(UpPlainClockReader(readerClock,
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n"),
            writer, terminal)
        /* Valid on the reader (so entry passes), foreign only to the writer. */
        @AssertThrows[IllegalArgumentException](upgradeHttp1(duplex, origin, request: request,
            options: IOOptions(deadline: Some(readerClock.now() + Duration.second))))
        @Expect(opens.load(), 0)
        @Expect(writer.text(), "")
        @Expect(terminal.abortCalls, 1)
    }
}

/* ---- terminal fence versus a suspended prefix read ---- */

/* A clock that parks inside its Nth `now()`, so a read can be suspended after
 * its slot admission and before its prefix copy. */
@When[test]
private class UpPausingClock <: Clock {
    private let base = ManualClock()
    private let gate = Monitor()
    private var calls: Int64 = 0
    private var pauseAt: Int64 = -1
    private var parked = false
    private var released = false

    /* Pause on the `delta`-th now() from this point, so absolute call
     * numbering during the handshake does not decide the test. */
    func armAfter(delta: Int64): Unit {
        synchronized(gate) { pauseAt = calls + delta; parked = false; released = false }
    }

    func awaitParked(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!parked && waited < 2000) { gate.wait(timeout: Duration.millisecond); waited++ }
        }
    }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }

    public func now(): MonotonicInstant {
        synchronized(gate) {
            calls++
            if (calls == pauseAt) {
                parked = true
                gate.notifyAll()
                while (!released) { gate.wait() }
            }
        }
        base.now()
    }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        base.scheduleWake(at, onDue)
    }
}

@When[test]
private class UpPausingReader <: DirectReader {
    private let storage = ByteBuffer()
    private var consumed: Int64 = 0
    let time: UpPausingClock

    init(clock: UpPausingClock, head: String) {
        time = clock
        storage.append(ByteView(head))
    }

    public prop clock: Clock { get() { time } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let view = storage.view()
        if (consumed >= view.size) { return 0 }
        let want = min(destination.size, view.size - consumed)
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        want
    }
}

@When[test]
@Test
class Http1UpgradedFenceTest {
    @TestCase
    func aSuspendedReadPublishesNoPrefixAfterTheTerminalDecision(): Unit {
        let clock = UpPausingClock()
        let wire = UpWire("")
        wire.reader.append("")
        let reader = UpPausingReader(clock,
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\nAB")
        let terminal = UpTerminal()
        let duplex = HttpDuplex(reader, wire.writer, terminal)
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let upgraded = match (upgradeHttp1(duplex, HttpOrigin.parse("http://example.test/"),
            request: Http1ClientRequest(HttpMethod("GET"), headers: fields.build()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        let target = Array<Byte>(2, repeat: 0u8)
        let deadline = IOOptions(deadline: Some(clock.now() + Duration.second))
        /* The read's own clock check is the 1st now(); its activity check,
         * which runs after the slot is admitted, is the 2nd. */
        clock.armAfter(2)
        let suspended = spawnScoped {
            try { upgraded.reader.read(target, options: deadline) } catch (error: IOException) { -1 }
        }
        clock.awaitParked()
        /* The terminal decision starts while the prefix copy is suspended. It
         * waits for that admitted reader, which is memory-only work. */
        /* Release only once the terminal decision is in force. */
        let gate = Monitor()
        let fenced = AtomicInt64(0)
        upgraded.awaitFenceForTest({ =>
            let _ = fenced.fetchAdd(1)
            synchronized(gate) { gate.notifyAll() }
        })
        let closing = spawnScoped { upgraded.close() }
        synchronized(gate) {
            var waited: Int64 = 0
            while (fenced.load() == 0 && waited < 2000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(fenced.load(), 1)
        }
        clock.release()
        suspended.await()
        closing.await()
        /* No prefix byte was published after the terminal started. */
        @Expect(target, [0u8, 0u8])
        @Expect(terminal.closeCalls, 1)
        @Expect(terminal.abortCalls, 0)
        /* And a later read reports the closed tunnel, not the remaining prefix. */
        @Expect(@AssertThrows[IOException](upgraded.reader.read(target, options: IOOptions())).kind,
            IOErrorKind.Closed)
        @Expect(target, [0u8, 0u8])
    }
}

/* ---- passed-options only probe, restricted directions, held refund ---- */

/* Uses *only* the options it is handed: it never captures a token, so a probe
 * that stopped propagating the caller's budget would hang here instead of
 * passing. */
@When[test]
private class UpOptionsOnlyBody <: DirectReader {
    /* Same domain as the connection: these options are the only budget. */
    private let time: Clock
    private let gate = Monitor()
    var readCalls: Int64 = 0
    private var entered = false

    init(clock: Clock) { time = clock }

    public prop clock: Clock { get() { time } }

    func awaitEntered(): Unit {
        synchronized(gate) {
            var waited: Int64 = 0
            while (!entered && waited < 2000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(entered)
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        synchronized(gate) {
            readCalls++
            entered = true
            gate.notifyAll()
        }
        /* Park in this read, answering only to the options it was given. */
        while (true) {
            try { options.checkActive(time) }
            catch (error: IOException) { throw error }
            synchronized(gate) { gate.wait(timeout: Duration.millisecond) }
        }
        0
    }
}

@When[test]
private class UpRestrictedWire {
    let reader = UpScriptedReader("")
    let writer = UpRecordingWriter()
    let terminal = UpTerminal()
    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

@When[test]
@Test
class Http1UpgradeHeldRefundTest {
    @TestCase
    func theProbeUsesOnlyThePassedOptionsAndReportsZeroPayload(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let connection = HttpClientConnection(origin, wire.duplex())
        let body = UpOptionsOnlyBody(connection.clock)
        let request = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(),
            body: Some(Http1MessageBody(Some(0), { => body })))
        let stop = CancellationSource()
        let result = Array<Option<IOException>>(1, repeat: None<IOException>)
        let task = spawnScoped {
            result[0] = try {
                let _ = connection.upgradeOwned(origin, request, IOOptions(token: stop.token))
                None<IOException>
            } catch (error: IOException) { Some(error) }
        }
        body.awaitEntered()
        /* Cancellation reaches the probe only through the options it was
         * handed; the fixture holds no second copy of the token. */
        stop.cancel()
        task.await()
        let stopped = result[0].getOrThrow()
        @Expect(stopped.kind, IOErrorKind.Cancelled)
        @Expect(stopped.transferred, 0)
        @Expect(wire.writer.text(), "")
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func anAlreadyStoppedCallerNeverOpensOrReadsTheBody(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let connection = HttpClientConnection(origin, wire.duplex())
        let opens = AtomicInt64(0)
        let body = Http1MessageBody(Some(0), { => let _ = opens.fetchAdd(1); DirectBytesReader(ByteView("")) })
        let request = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(), body: Some(body))
        @AssertThrows[IOException](connection.upgradeOwned(origin, request,
            IOOptions(deadline: Some(connection.clock.now() - Duration.second))))
        @Expect(opens.load(), 0)
        @Expect(wire.writer.text(), "")
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func aBudgetThatExpiresDuringTheProbeEndsItWithZeroPayload(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let connection = HttpClientConnection(origin, wire.duplex())
        let body = UpOptionsOnlyBody(connection.clock)
        let request = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(),
            body: Some(Http1MessageBody(Some(0), { => body })))
        /* Due shortly after the probe is admitted, so it is valid on entry and
         * ends the read from inside the read's own options. */
        let due = connection.clock.now() + 300 * Duration.millisecond
        let result = Array<Option<IOException>>(1, repeat: None<IOException>)
        let task = spawnScoped {
            result[0] = try {
                let _ = connection.upgradeOwned(origin, request, IOOptions(deadline: Some(due)))
                None<IOException>
            } catch (error: IOException) { Some(error) }
        }
        body.awaitEntered()
        task.await()
        let expired = result[0].getOrThrow()
        @Expect(expired.transferred, 0)
        @Expect(wire.writer.text(), "")
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func exportedDirectionsCannotReachThePhysicalTerminal(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let wire = UpRestrictedWire()
        wire.reader.append("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\np")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let upgraded = match (upgradeHttp1(wire.duplex(), origin,
            request: Http1ClientRequest(HttpMethod("GET"), headers: fields.build()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* Neither direction is the original triple, so neither can be cast to
         * the terminal the caller handed in. */
        @Expect((upgraded.writer as DirectResource).isNone())
        @Expect((upgraded.reader as DirectResource).isNone())
        /* The published pair form is restricted the same way, and its writer
         * keeps a TCP half-close without exposing termination. */
        @Expect((upgraded.duplex.reader as DirectResource).isNone())
        @Expect((upgraded.duplex.writer as DirectResource).isNone())
        /* The pair form's terminal is the fenced owner itself. */
        @Expect((upgraded.duplex.resource as HttpPhysicalRetirementEvidence).isNone())
        @Expect(refEq(upgraded.duplex.clock.now().domain, upgraded.clock.now().domain))
        @Expect((upgraded.writer as Object).isSome())
        let buffer = Array<Byte>(1, repeat: 0u8)
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 1)
        @Expect(String.fromUtf8(buffer), "p")
        @Expect(upgraded.prefetched.size, 1)
        upgraded.close()
        @Expect(wire.terminal.closeCalls, 1)
    }

    @TestCase
    func aFailedTerminalAttemptStaysRetryableAndThenRefundsOnce(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let upgraded = match (upgradeHttp1(wire.duplex(), origin,
            request: Http1ClientRequest(HttpMethod("GET"), headers: fields.build()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* The graceful close fails below the wrapper: the original diagnostic
         * is reported once, and the attempt is not remembered as a veto. */
        let failedClose = IOException(IOErrorKind.Other, 0)
        wire.terminal.closeFailure = Some(failedClose)
        @Expect(refEq(@AssertThrows[IOException](upgraded.close()), failedClose))
        @Expect(upgraded.heldForTest, true)
        @Expect(upgraded.refundedForTest, false)
        /* A later explicit abort reaches the owner and confirms retirement. */
        wire.terminal.closeFailure = None
        upgraded.abort()
        @Expect(wire.terminal.abortCalls, 1)
        @Expect(upgraded.refundedForTest, true)
        /* A stale diagnostic is not replayed after a confirmed retirement. */
        upgraded.close()
        upgraded.abort()
        @Expect(wire.terminal.abortCalls, 1)
    }

    @TestCase
    func aRejectedTerminalArgumentHoldsTheChargeAndALaterConfirmationRefundsOnce(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let first = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let successor = UpWire("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = UpClientAssembly(first, successor)
        let client = singleSlotClient(HttpRoute(assembly))
        let tunnel = match (client.upgrade("http://example.test/chat",
            Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* A foreign domain is rejected before the fence: no terminal decision,
         * no settlement, and the physical owner is untouched. */
        let foreignClock = ManualClock()
        @AssertThrows[IllegalArgumentException](tunnel.close(
            options: IOOptions(deadline: Some(foreignClock.now() + Duration.second))))
        @Expect(first.terminal.closeCalls + first.terminal.abortCalls, 0)
        @Expect(client.observationSnapshot().drainingConnections, 1)
        /* The real, confirmed terminal now refunds the charge exactly once. */
        tunnel.close()
        @Expect(first.terminal.closeCalls, 1)
        @Expect(client.observationSnapshot().drainingConnections, 0)
        let next = client.request("http://example.test/next", Http1ClientRequest(HttpMethod("GET")))
        @Expect(next.head.status, 200u16)
        let _ = next.release()
        @Expect(assembly.calls, 2)
        /* A repeat terminal action cannot take a second refund or touch the
         * successor. */
        tunnel.close()
        tunnel.abort()
        @Expect(first.terminal.closeCalls, 1)
        @Expect(assembly.calls, 2)
        client.close()
    }

    @TestCase
    func anActiveLowerReadDoesNotBlockTheTerminal(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let parked = UpParkedWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let upgraded = match (upgradeHttp1(parked.duplex(), origin,
            request: Http1ClientRequest(HttpMethod("GET"), headers: fields.build()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* A view with an exhausted prefix parks inside the transport. */
        let target = Array<Byte>(1, repeat: 0u8)
        let reading = spawnScoped {
            try { upgraded.reader.read(target, options: IOOptions()) } catch (error: IOException) { -1 }
        }
        parked.reader.awaitEntered()
        /* While that lower read is still parked, the terminal must complete on
         * its own; it must not wait for the read's permission. */
        let gate = Monitor()
        let closed = AtomicInt64(0)
        let closing = spawnScoped {
            upgraded.close()
            let _ = closed.fetchAdd(1)
            synchronized(gate) { gate.notifyAll() }
        }
        synchronized(gate) {
            var waited: Int64 = 0
            while (closed.load() == 0 && waited < 2000) { gate.wait(timeout: Duration.millisecond); waited++ }
            @Expect(closed.load(), 1)
        }
        @Expect(parked.terminal.closeCalls, 1)
        /* The parked read then ends on the transport's own stop. */
        parked.reader.release()
        let _ = reading.await()
        closing.await()
    }
}

/* A terminal that states its own physical verdict, to pin both directions of
 * the receipt classifier. */
@When[test]
private class UpVerdictTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    private let verdict: Bool
    var closeCalls = 0
    var abortCalls = 0

    init(verdict: Bool) { this.verdict = verdict }

    public prop clock: Clock { get() { SystemClock() } }
    public func close(options!: IOOptions = IOOptions()): Unit { closeCalls++ }
    public func abort(): Unit { abortCalls++ }
    public func isClosed(): Bool { closeCalls + abortCalls > 0 }
    public func physicalRetirementConfirmed(): Bool { verdict }
}

@When[test]
@Test
class Http1RetirementReceiptTest {
    @TestCase
    func anExplicitUnconfirmedVerdictIsAMissingReceiptAndAConfirmedOneIsNot(): Unit {
        let denied = UpVerdictTerminal(false)
        let refusal = @AssertThrows[HttpAssemblyException](requireHttpTransportRetired(denied))
        @Expect(refusal.code == HttpAssemblyErrorCode.MessageFailed)
        /* The same rule reaches the success-path classifier. */
        let asFate = http1RetirementAfterTerminal(denied, None)
        match (asFate) {
            case Http1TransportEnd.Unconfirmed(_) => ()
            case _ => @Fail("an explicit false verdict must not read as retired")
        }
        let granted = UpVerdictTerminal(true)
        requireHttpTransportRetired(granted)
        @Expect(confirmedHttpStreamRetirement(granted))
        match (http1RetirementAfterTerminal(granted, None)) {
            case Http1TransportEnd.Retired => ()
            case _ => @Fail("a confirmed verdict must read as retired")
        }
    }
}

/* A terminal whose physical proof appears only on the second attempt, so the
 * held-then-confirmed recovery path is exercised for real. */
@When[test]
private class UpLateProofTerminal <: DirectResource & HttpPhysicalRetirementEvidence {
    var confirmed = false
    var closeCalls = 0
    var abortCalls = 0
    private var closed = false

    public prop clock: Clock { get() { SystemClock() } }
    public func isClosed(): Bool { closed }
    public func physicalRetirementConfirmed(): Bool { confirmed }

    /* A logical close that succeeds while the endpoint receipt is still
     * absent: exactly the state that must not refund the charge. */
    public func close(options!: IOOptions = IOOptions()): Unit {
        closeCalls++
        closed = true
    }

    public func abort(): Unit {
        abortCalls++
        closed = true
    }
}

@When[test]
private class UpLateProofWire {
    let reader = UpScriptedReader("")
    let writer = UpRecordingWriter()
    let terminal = UpLateProofTerminal()
    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* Serves exactly one switch head, then holds the same terminal. */
@When[test]
private class UpLateProofAssembly <: HttpConnectionAssembly {
    private let wire: UpLateProofWire
    var calls: Int64 = 0
    init(wire: UpLateProofWire) {
        this.wire = wire
        wire.reader.append("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
    }
    public prop clock: Clock { get() { wire.reader.clock } }
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        calls++
        if (calls > 1) { throw IllegalStateException("unexpected extra dial") }
        wire.duplex()
    }
}

@When[test]
@Test
class Http1UpgradeProxyAndRecoveryTest {
    @TestCase
    func aForwardProxyUpgradeSendsTheAbsoluteFormAndSelectedCredential(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let assembly = UpClientAssembly(wire)
        let proxy = HttpProxyConfig(HttpProxyEndpoint.hostname("proxy.example.test", 8080),
            authorizationProvider: Some(UpUploadProxyAuthorization()))
        let client = singleSlotClient(HttpRoute(assembly, proxy: Some(proxy)))
        try {
            let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1").build()
            match (client.upgrade("http://example.test/upload",
                Http1ClientRequest(HttpMethod("GET"), headers: fields))) {
                case Http1UpgradeResult.Upgraded(_, protocol, tunnel, _) =>
                    @Expect(protocol, "review/1")
                    tunnel.close()
                case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
            }
            /* The selected proxy receives the absolute-form target and the
             * credential the ordinary client would send, not origin-form. */
            let written = wire.writer.text()
            @Expect(written.startsWith("GET http://example.test/upload HTTP/1.1\r\n"), true)
            @Expect(written.contains("Proxy-Authorization: Basic only-for-upload\r\n"), true)
        } finally { client.close() }
    }

    @TestCase
    func aHeldChargeIsRefundedOnceByALaterConfirmedTerminal(): Unit {
        let wire = UpLateProofWire()
        let assembly = UpLateProofAssembly(wire)
        let client = singleSlotClient(HttpRoute(assembly))
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1").build()
        let tunnel = match (client.upgrade("http://example.test/chat",
            Http1ClientRequest(HttpMethod("GET"), headers: fields))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* First terminal: the physical failure and the missing receipt are
         * reported, and the charge stays held rather than refunded. */
        @AssertThrows[HttpAssemblyException](tunnel.close())
        @Expect(wire.terminal.closeCalls, 1)
        @Expect(tunnel.heldForTest, true)
        @Expect(tunnel.refundedForTest, false)
        @Expect(client.observationSnapshot().drainingConnections, 1)
        /* The endpoint's real retirement lands; the next terminal refunds. */
        wire.terminal.confirmed = true
        tunnel.close()
        @Expect(tunnel.refundedForTest, true)
        @Expect(tunnel.heldForTest, false)
        @Expect(client.observationSnapshot().drainingConnections, 0)
        /* A repeat cannot take a second refund or touch the owner again. */
        let before = wire.terminal.closeCalls
        tunnel.close()
        tunnel.abort()
        @Expect(wire.terminal.closeCalls, before)
        @Expect(wire.terminal.abortCalls, 0)
        client.close()
    }
}

/* ---- pooled HttpClient.upgrade ---- */

@When[test]
private func singleSlotClient(route: HttpRoute): HttpClient {
    HttpClient(route, poolPolicy: Some(Http1PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumIdleConnections: 1, maximumWaiters: 4)))
}

@When[test]
private func upgradeFields(): HttpHeaders {
    HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1").build()
}

@When[test]
@Test
class Http1PooledUpgradeTest {
    @TestCase
    func mismatchedPairingNeverDialsOrDisturbsAHealthyPooledTransport(): Unit {
        let wire = UpWire("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = UpClientAssembly(wire)
        let client = singleSlotClient(HttpRoute(assembly))
        try {
            let first = client.request("http://example.test/first", Http1ClientRequest(HttpMethod("GET")))
            @Expect(first.release() == Http1Release.Reusable)
            /* Three locally invalid pairings: CONNECT, no Connection: upgrade,
             * and a non-empty body. None may reach the pool. */
            let connect = Http1ClientRequest(HttpMethod("CONNECT"), headers: upgradeFields())
            @AssertThrows[HttpAssemblyException](client.upgrade("http://example.test/x", connect))
            let noConnection = Http1ClientRequest(HttpMethod("GET"),
                headers: HttpHeaders.builder().add("Upgrade", "review/1").build())
            @AssertThrows[HttpAssemblyException](client.upgrade("http://example.test/x", noConnection))
            let body = Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields(),
                body: Some(Http1MessageBody.bytes(ByteView("x"))))
            @AssertThrows[HttpAssemblyException](client.upgrade("http://example.test/x", body))
            @Expect(assembly.calls, 1)
            /* The pre-existing connection is still healthy and still reused. */
            wire.reader.append("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            let second = client.request("http://example.test/second", Http1ClientRequest(HttpMethod("GET")))
            @Expect(second.release() == Http1Release.Reusable)
            @Expect(assembly.calls, 1)
        } finally { client.close() }
        @Expect(wire.terminal.closeCalls, 1)
    }

    @TestCase
    func refusedUpgradeIsTheExistingReadableResponseAndIsNeverReused(): Unit {
        let wire = UpWire("HTTP/1.1 400 Bad Request\r\nContent-Length: 6\r\n\r\ndenied")
        let successor = UpWire("HTTP/1.1 204 No Content\r\n\r\n")
        let assembly = UpClientAssembly(wire, successor)
        let client = singleSlotClient(HttpRoute(assembly))
        try {
            let response = match (client.upgrade("http://example.test/chat",
                Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
                case Http1UpgradeResult.Refused(value) => value
                case Http1UpgradeResult.Upgraded(_, _, _, _) => throw IllegalStateException("400 is not a switch")
            }
            @Expect(response.head.status, 400u16)
            let buffer = Array<Byte>(6, repeat: 0u8)
            @Expect(response.read(buffer), 6)
            @Expect(String.fromUtf8(buffer), "denied")
            /* A refused switch is an answered HTTP message: the connection is
             * not reused, exactly like the CONNECT refusal lane. */
            @Expect(response.release() == Http1Release.Discarded)
            let next = client.request("http://example.test/next", Http1ClientRequest(HttpMethod("GET")))
            @Expect(next.head.status, 204u16)
            @Expect(assembly.calls, 2)
        } finally { client.close() }
    }

    @TestCase
    func theSoleQuotaStaysChargedUntilTheTransferredOwnerConfirmsRetirement(): Unit {
        let first = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\nfirst")
        let second = UpWire("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = UpClientAssembly(first, second)
        let client = singleSlotClient(HttpRoute(assembly))
        try {
            let tunnel = match (client.upgrade("http://example.test/chat",
                Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
                case Http1UpgradeResult.Upgraded(_, protocol, value, _) =>
                    @Expect(protocol, "review/1")
                    value
                case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
            }
            /* Held: draining, never leased and never reusable. */
            let held = client.observationSnapshot()
            @Expect(held.leasedConnections, 0)
            @Expect(held.idleConnections, 0)
            @Expect(held.drainingConnections, 1)
            let bytes = Array<Byte>(5, repeat: 0u8)
            @Expect(tunnel.reader.read(bytes, options: IOOptions()), 5)
            @Expect(String.fromUtf8(bytes), "first")
            /* Confirmed close returns the one charge and admits a successor. */
            tunnel.close()
            let freed = client.observationSnapshot()
            @Expect(freed.leasedConnections + freed.idleConnections + freed.drainingConnections, 0)
            let next = client.request("http://example.test/next", Http1ClientRequest(HttpMethod("GET")))
            @Expect(next.head.status, 200u16)
            @Expect(next.release() == Http1Release.Reusable)
            @Expect(assembly.calls, 2)
        } finally { client.close() }
    }

    @TestCase
    func closingTheClientLeavesTheTransferredBytesUsable(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\nprefix")
        let assembly = UpClientAssembly(wire)
        let client = singleSlotClient(HttpRoute(assembly))
        let tunnel = match (client.upgrade("http://example.test/chat",
            Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* Neither close path may revoke or await another protocol's duplex. */
        client.close()
        let bytes = Array<Byte>(6, repeat: 0u8)
        @Expect(tunnel.reader.read(bytes, options: IOOptions()), 6)
        @Expect(String.fromUtf8(bytes), "prefix")
        wire.reader.append("after")
        @Expect(tunnel.reader.read(bytes, options: IOOptions()), 5)
        @Expect(String.fromUtf8(Array<Byte>(5, { index => bytes[index] })), "after")
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 0)
        tunnel.close()
        @Expect(wire.terminal.closeCalls, 1)
        @Expect(wire.terminal.abortCalls, 0)
    }

    @TestCase
    func aConfirmedCloseWakesAParkedPoolWaiterWithoutAPoll(): Unit {
        let first = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let second = UpWire("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let assembly = UpClientAssembly(first, second)
        let client = singleSlotClient(HttpRoute(assembly))
        let tunnel = match (client.upgrade("http://example.test/chat",
            Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* The successor must be parked in the same admission queue the pool
         * uses for ordinary requests. */
        /* Demonstrably parked: the pool reports its own admission step, so no
         * observer snapshot is consulted between parking and the close. */
        let gate = Monitor()
        let registered = AtomicInt64(0)
        client.testPoolBoundary({ at =>
            if (at == "register") { let _ = registered.fetchAdd(1) }
            synchronized(gate) { gate.notifyAll() }
        })
        let parked = spawnScoped {
            client.request("http://example.test/successor", Http1ClientRequest(HttpMethod("GET")))
        }
        synchronized(gate) {
            var waited: Int64 = 0
            while (registered.load() == 0 && waited < 2000) {
                gate.wait(timeout: Duration.millisecond)
                waited++
            }
            @Expect(registered.load(), 1)
        }
        /* Nothing else observes the pool: the close acknowledgement itself
         * returns the charge and admits the parked waiter. */
        tunnel.close()
        let response = parked.await()
        @Expect(response.head.status, 200u16)
        @Expect(response.release() == Http1Release.Reusable)
        @Expect(assembly.calls, 2)
        client.close()
    }

    @TestCase
    func anUnconfirmedTransferRetirementKeepsItsCharge(): Unit {
        let wire = UpWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let assembly = UpClientAssembly(wire)
        let client = singleSlotClient(HttpRoute(assembly))
        let tunnel = match (client.upgrade("http://example.test/chat",
            Http1ClientRequest(HttpMethod("GET"), headers: upgradeFields()))) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        /* The physical owner reports no retirement receipt: the charge holds. */
        let failedAbort = IOException(IOErrorKind.Other, 0)
        wire.terminal.abortFailure = Some(failedAbort)
        /* The original cleanup failure is preserved unchanged. */
        let failure = @AssertThrows[IOException](tunnel.abort())
        @Expect(refEq(failure, failedAbort))
        let held = client.observationSnapshot()
        @Expect(held.leasedConnections, 0)
        @Expect(held.drainingConnections, 1)
        @Expect(assembly.calls, 1)
        /* The retained, unconfirmed charge is reported rather than dropped. */
        @AssertThrows[IOException](client.close())
    }
}

/* ---- shared read slot, edge ordering and write-clock domains ---- */

/* Serves the scripted response head, then parks inside the next lower read
 * until released, so an overlapping read from another view is provably
 * concurrent with real lower I/O. */
@When[test]
private class UpParkedReader <: DirectReader {
    let time = ManualClock()
    private let gate = Monitor()
    private let storage = ByteBuffer()
    private var consumed: Int64 = 0
    var entered = false
    var released = false
    var readCalls: Int64 = 0

    init(head: String) { storage.append(ByteView(head)) }

    public prop clock: Clock { get() { time } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let view = storage.view()
        if (consumed < view.size) {
            let want = min(destination.size, view.size - consumed)
            for (index in 0..want) { destination[index] = view[consumed + index] }
            consumed += want
            return want
        }
        synchronized(gate) {
            readCalls++
            if (entered) { return 0 }
            entered = true
            gate.notifyAll()
            while (!released) { gate.wait() }
        }
        0
    }

    func awaitEntered(): Unit { synchronized(gate) { while (!entered) { gate.wait() } } }

    func release(): Unit { synchronized(gate) { released = true; gate.notifyAll() } }
}

@When[test]
private class UpParkedWire {
    let reader: UpParkedReader
    let writer = UpRecordingWriter()
    let terminal = UpTerminal()

    init(head: String) { reader = UpParkedReader(head) }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

@When[test]
private func twoClockUpgrade(response: String, readerClock: Clock, writerClock: Clock): HttpDuplex {
    HttpDuplex(UpPlainClockReader(readerClock, response), UpPlainClockWriter(writerClock), UpTerminal())
}

@When[test]
private class UpPlainClockReader <: DirectReader {
    private let time: Clock
    private let storage = ByteBuffer()
    private var consumed: Int64 = 0

    init(clock: Clock, text: String) {
        time = clock
        storage.append(ByteView(text))
    }

    public prop clock: Clock { get() { time } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let view = storage.view()
        if (consumed >= view.size) { return 0 }
        let want = min(destination.size, view.size - consumed)
        for (index in 0..want) { destination[index] = view[consumed + index] }
        consumed += want
        want
    }
}

@When[test]
private class UpPlainClockWriter <: DirectWriter {
    private let time: Clock
    private let storage = ByteBuffer()

    init(clock: Clock) { time = clock }

    public prop clock: Clock { get() { time } }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        /* A real capability rejects a deadline from another clock domain. */
        options.checkClock(time)
        storage.append(source)
        source.size
    }

    func text(): String { String.fromUtf8(storage.toArray()) }
}

@When[test]
@Test
class Http1UpgradedReadSlotTest {
    @TestCase
    func anOverlappingReadAcrossViewsIsBusyAndConsumesNothing(): Unit {
        /* Prefix empty: the parked read is a real lower read, not a prefix copy. */
        let wire = UpParkedWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n")
        let origin = HttpOrigin.parse("http://example.test/")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
        let upgraded = match (upgradeHttp1(wire.duplex(), origin, request: request)) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        let idleView = upgraded.readerWithStreamReadIdle(policy: NetworkTimeoutPolicy(streamReadIdle: Duration.second))
        let plainTarget = Array<Byte>(1, repeat: 0u8)
        let idleTarget = Array<Byte>(1, repeat: 0u8)
        let parked = spawnScoped { upgraded.reader.read(plainTarget, options: IOOptions()) }
        wire.reader.awaitEntered()
        /* The second view, aliasing the same cursor, must not touch the offset. */
        let busy = @AssertThrows[IOException](idleView.read(idleTarget, options: IOOptions()))
        @Expect(busy.kind == IOErrorKind.Busy && busy.transferred == 0)
        @Expect(idleTarget, [0u8])
        @Expect(wire.reader.readCalls, 1)
        wire.reader.release()
        @Expect(parked.await(), 0)
        /* The slot is free again and the clean end of stream is observable. */
        @Expect(idleView.read(idleTarget, options: IOOptions()), 0)
        upgraded.close()
        @Expect(wire.terminal.closeCalls, 1)
    }

    @TestCase
    func closedAndForeignClockAreCheckedBeforeTheEmptyReadFastPath(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
        let wire = UpIdleWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\nkb")
        let upgraded = match (upgradeHttp1(wire.duplex(), origin, request: request)) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        let idleView = upgraded.readerWithStreamReadIdle(policy: streamIdlePolicy(Duration.second))
        let empty = Array<Byte>(0, repeat: 0u8)
        let baseline = wire.reader.readCalls
        /* A foreign clock domain is an argument error, even for an empty read. */
        let foreignClock = ManualClock()
        @AssertThrows[IllegalArgumentException](idleView.read(empty,
            options: IOOptions(deadline: Some(foreignClock.now() + Duration.second))))
        @Expect(wire.reader.readCalls, baseline)
        /* A closed tunnel is a lifecycle failure, even for an empty read. */
        let other = UpIdleWire("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\nk")
        let closedTunnel = match (upgradeHttp1(other.duplex(), origin, request: request)) {
            case Http1UpgradeResult.Upgraded(_, _, value, _) => value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        let closedView = closedTunnel.readerWithStreamReadIdle(policy: streamIdlePolicy(Duration.second))
        closedTunnel.close()
        let failure = @AssertThrows[IOException](closedView.read(empty, options: IOOptions()))
        @Expect(failure.kind == IOErrorKind.Closed && failure.transferred == 0)
        /* The live tunnel still answers an empty read with zero and no I/O. */
        @Expect(idleView.read(empty, options: IOOptions()), 0)
        @Expect(wire.reader.readCalls, baseline)
        upgraded.close()
    }
}

@When[test]
@Test
class Http1UpgradeWriteClockTest {
    @TestCase
    func aValidTwoClockDuplexWritesWithoutADeadlineArgumentError(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        /* requestWrite cap set, no caller deadline: the cap is derived on the
         * writer's own domain and must not be compared against the reader's. */
        let request = Http1ClientRequest(HttpMethod("GET"),
            NetworkTimeoutPolicy(requestWrite: Some(Duration.second)), headers: fields.build())
        let readerClock = ManualClock()
        let writerClock = ManualClock()
        let duplex = twoClockUpgrade("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" +
            "Upgrade: review/1\r\n\r\n", readerClock, writerClock)
        let upgraded = match (upgradeHttp1(duplex, origin, request: request)) {
            case Http1UpgradeResult.Upgraded(_, protocol, value, _) =>
                @Expect(protocol, "review/1")
                value
            case Http1UpgradeResult.Refused(_) => throw IllegalStateException("101 was not a switch")
        }
        upgraded.close()
    }

    @TestCase
    func anAbsoluteDeadlineFromEitherForeignDomainWritesNothing(): Unit {
        let origin = HttpOrigin.parse("http://example.test/")
        let fields = HttpHeaders.builder().add("Connection", "Upgrade").add("Upgrade", "review/1")
        let request = Http1ClientRequest(HttpMethod("GET"), headers: fields.build())
        let readerClock = ManualClock()
        let writerClock = ManualClock()
        let stranger = ManualClock()
        for (clock in [readerClock, writerClock, stranger]) {
            let writer = UpPlainClockWriter(writerClock)
            let terminal = UpTerminal()
            let duplex = HttpDuplex(UpPlainClockReader(readerClock,
                "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: review/1\r\n\r\n"),
                writer, terminal)
            let wrong = if (refEq(clock.now().domain, readerClock.now().domain) ||
                refEq(clock.now().domain, writerClock.now().domain)) { stranger } else { clock }
            @AssertThrows[IllegalArgumentException](upgradeHttp1(duplex, origin, request: request,
                options: IOOptions(deadline: Some(wrong.now() + Duration.second))))
            @Expect(writer.text(), "")
            @Expect(terminal.abortCalls, 1)
        }
    }
}

/* ---- upgraded-stream read idle budget ---- */

/*
 * A duplex whose reader observes the effective budget of each read that must
 * wait on it. The transport blocks until that budget is due and then reports
 * the caller's stop, exactly as an I/O host does; with no deadline it reports
 * a clean end of stream. No timer is installed by the reader.
 */
@When[test]
private class UpIdleReader <: DirectReader {
    let time = ManualClock()
    private let storage = ByteBuffer()
    private var consumed = 0
    private var calls: Int64 = 0
    var lastBudget: ?MonotonicInstant = None

    init(text: String) { storage.append(ByteView(text)) }

    func append(text: String): Unit { storage.append(ByteView(text)) }

    public prop clock: Clock { get() { time } }

    prop readCalls: Int64 { get() { calls } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        calls++
        let view = storage.view()
        if (consumed < view.size) {
            let want = min(destination.size, view.size - consumed)
            for (index in 0..want) { destination[index] = view[consumed + index] }
            consumed += want
            return want
        }
        lastBudget = options.deadline
        if (let Some(due) <- options.deadline) {
            let wait = due - time.now()
            if (wait > Duration.Zero) { time.advance(wait) }
            options.checkActive(time)
        }
        0
    }
}

@When[test]
private class UpIdleWire {
    let reader: UpIdleReader
    let writer = UpRecordingWriter()
    let terminal = UpTerminal()

    init(inbound: String) { reader = UpIdleReader(inbound) }

    func duplex(): HttpDuplex { HttpDuplex(reader, writer, terminal) }
}

/* The caller's own budget is generous, so only the selected idle can win. */
@When[test]
private func expectStreamIdleFailure(view: DirectReader, idle: Duration, reader: UpIdleReader): Unit {
    let buffer = Array<Byte>(1, repeat: 0u8)
    let start = reader.time.instant
    let failure = @AssertThrows[Http1StageTimeout](view.read(buffer,
        options: IOOptions(deadline: Some(start + Duration.second))))
    match (failure.stage) {
        case NetworkStage.StreamReadIdle => ()
        case _ => @Fail("upgraded read idle lost its stream stage")
    }
    @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
    @Expect(reader.lastBudget, Some(start + idle))
}

/* Pinned SDK cannot compare interface values with `refEq`, so identity is
 * checked on the concrete reader classes these fixtures use. */
@When[test]
private func sameDirectReader(left: DirectReader, right: DirectReader): Bool {
    match ((left, right)) {
        case (a: UpScriptedReader, b: UpScriptedReader) => refEq(a, b)
        case (a: UpIdleReader, b: UpIdleReader) => refEq(a, b)
        case (a: UpgradedPrefixedReader, b: UpgradedPrefixedReader) => refEq(a, b)
        case _ => false
    }
}

@When[test]
private func streamIdlePolicy(idle: Duration): NetworkTimeoutPolicy {
    NetworkTimeoutPolicy(streamReadIdle: idle)
}

@When[test]
@Test
class Http1UpgradeStreamIdleTest {
    @TestCase
    func upgradeHandoffAppliesStreamReadIdleOnlyToTransportReads(): Unit {
        let wire = UpIdleWire("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: Upgrade\r\nUpgrade: review/1\r\n\r\nFIRSTFRAME")
        let connection = Http1ServerConnection(wire.duplex(), ownership: Http1ConnectionOwnership.Borrowed)
        let _ = connection.nextRequest().getOrThrow()
        let upgraded = connection.completeUpgrade()
        let bounded = upgraded.readerWithStreamReadIdle(policy: streamIdlePolicy(5 * Duration.millisecond))
        @Expect(String.fromUtf8(upgraded.prefetched.toArray()), "FIRSTFRAME")

        /* Prefetched bytes are delivered immediately: no lower read, no budget
         * derivation and no idle timer. */
        let calls = wire.reader.readCalls
        let started = wire.reader.time.instant
        let buffer = Array<Byte>(16, repeat: 0u8)
        @Expect(bounded.read(buffer, options: IOOptions()), 10)
        @Expect(String.fromUtf8(Array<Byte>(10, { index => buffer[index] })), "FIRSTFRAME")
        @Expect(wire.reader.readCalls, calls)
        @Expect(wire.reader.time.instant, started)
        @Expect(wire.reader.time.pending, 0)

        /* Only the lower read consumes the selected budget, and it installs
         * no timer of its own. */
        expectStreamIdleFailure(bounded, 5 * Duration.millisecond, wire.reader)
        @Expect(wire.reader.time.pending, 0)
    }

    @TestCase
    func callerTighterBudgetKeepsItsOwnErrorIdentity(): Unit {
        let wire = UpIdleWire("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: Upgrade\r\nUpgrade: review/1\r\n\r\nX")
        let connection = Http1ServerConnection(wire.duplex(), ownership: Http1ConnectionOwnership.Borrowed)
        let _ = connection.nextRequest().getOrThrow()
        let bounded = connection.completeUpgrade()
            .readerWithStreamReadIdle(policy: streamIdlePolicy(Duration.second))
        let start = wire.reader.time.instant
        let output = Array<Byte>(1, repeat: 0u8)
        @Expect(bounded.read(output, options: IOOptions()), 1)

        let failure = @AssertThrows[IOException](bounded.read(output,
            options: IOOptions(deadline: Some(start + 2 * Duration.millisecond))))
        @Expect(!(failure as Http1StageTimeout).isSome())
        @Expect(failure.kind == IOErrorKind.TimedOut && failure.transferred == 0)
        @Expect(wire.reader.lastBudget, Some(start + 2 * Duration.millisecond))
    }

    @TestCase
    func upgradeWithoutSelectionKeepsTheCallerReadContext(): Unit {
        let wire = UpIdleWire("GET /chat HTTP/1.1\r\nHost: example.test\r\n" +
            "Connection: Upgrade\r\nUpgrade: review/1\r\n\r\n")
        let connection = Http1ServerConnection(wire.duplex(), ownership: Http1ConnectionOwnership.Borrowed)
        let _ = connection.nextRequest().getOrThrow()
        let upgraded = connection.completeUpgrade()
        let buffer = Array<Byte>(1, repeat: 0u8)
        /* No selected stream idle: an unbounded read is a clean protocol end. */
        /* An uncapped policy hands back the ordinary reader itself. */
        let boxed = upgraded.readerWithStreamReadIdle(policy: NetworkTimeoutPolicy())
        @Expect(sameDirectReader(boxed, upgraded.reader))
        @Expect(upgraded.reader.read(buffer, options: IOOptions()), 0)
        @Expect(wire.reader.lastBudget.isNone())
        /* A caller deadline is forwarded untouched and keeps its own identity. */
        let start = wire.reader.time.instant
        let failure = @AssertThrows[IOException](upgraded.reader.read(buffer,
            options: IOOptions(deadline: Some(start + Duration.second))))
        @Expect(!(failure as Http1StageTimeout).isSome())
        @Expect(wire.reader.lastBudget, Some(start + Duration.second))
    }

    @TestCase
    func connectHandoffAppliesStreamReadIdleOnlyWhenRequested(): Unit {
        let bounded = UpIdleWire("HTTP/1.1 200 Connection Established\r\n\r\nTUNNEL")
        let origin = HttpOrigin.parse("https://example.test/")
        let tunnelView = match (connectHttp1(bounded.duplex(), origin)) {
            case Http1ConnectResult.Connected(_, tunnel, _) =>
                tunnel.readerWithStreamReadIdle(policy: streamIdlePolicy(5 * Duration.millisecond))
            case Http1ConnectResult.Refused(_) => throw IllegalStateException("CONNECT was not detached")
        }
        let buffer = Array<Byte>(8, repeat: 0u8)
        @Expect(tunnelView.read(buffer, options: IOOptions()), 6)
        @Expect(String.fromUtf8(Array<Byte>(6, { index => buffer[index] })), "TUNNEL")
        expectStreamIdleFailure(tunnelView, 5 * Duration.millisecond, bounded.reader)

        let proxy = UpIdleWire("HTTP/1.1 200 Connection Established\r\n\r\n")
        let tunnel = match (connectHttp1(proxy.duplex(), origin)) {
            case Http1ConnectResult.Connected(_, value, _) => value
            case Http1ConnectResult.Refused(_) => throw IllegalStateException("CONNECT was not detached")
        }
        @Expect(tunnel.reader.read(buffer, options: IOOptions()), 0)
        @Expect(proxy.reader.lastBudget.isNone())
    }

    @TestCase
    func serverConnectTakeoverAppliesTheSelectedPolicyAfterDetach(): Unit {
        let wire = UpIdleWire("CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\nTUNNEL")
        let connection = Http1ServerConnection(wire.duplex(), ownership: Http1ConnectionOwnership.Borrowed)
        let _ = connection.nextRequest().getOrThrow()
        /* A non-positive cap is refused by the policy value itself, so the
         * selection can never install an already-expired idle. */
        @AssertThrows[IllegalArgumentException](NetworkTimeoutPolicy(streamReadIdle: Duration.Zero))
        let tunnel = connection.completeConnect()
        @Expect(connection.isDetached)
        let bounded = tunnel.readerWithStreamReadIdle(policy: streamIdlePolicy(5 * Duration.millisecond))
        let buffer = Array<Byte>(8, repeat: 0u8)
        @Expect(bounded.read(buffer, options: IOOptions()), 6)
        expectStreamIdleFailure(bounded, 5 * Duration.millisecond, wire.reader)
    }

    @TestCase
    func alternatingViewsDrainOneSharedPrefixCursorExactlyOnce(): Unit {
        let wire = UpIdleWire("HTTP/1.1 200 Connection Established\r\n\r\nABCDEFG")
        let tunnel = match (connectHttp1(wire.duplex(), HttpOrigin.parse("https://example.test/"))) {
            case Http1ConnectResult.Connected(_, value, _) => value
            case Http1ConnectResult.Refused(_) => throw IllegalStateException("CONNECT was not detached")
        }
        /* An uncapped policy is the same reader, not a second owner. */
        let same = tunnel.readerWithStreamReadIdle(policy: NetworkTimeoutPolicy())
        @Expect(sameDirectReader(same, tunnel.reader))
        let bounded = tunnel.readerWithStreamReadIdle(policy: streamIdlePolicy(500 * Duration.millisecond))

        /* Alternating views over one prefix: no byte repeats and none is lost. */
        let collected = ByteBuffer()
        let one = Array<Byte>(1, repeat: 0u8)
        for (index in 0..7) {
            let view = if (index % 2 == 0) { tunnel.reader } else { bounded }
            @Expect(view.read(one, options: IOOptions()), 1)
            collected.append(ByteView(String.fromUtf8(one)))
        }
        @Expect(String.fromUtf8(collected.toArray()), "ABCDEFG")
        /* Prefix is exhausted: the idle view now reaches the transport, and
         * the ordinary view reports the same end of stream. */
        let idleStart = wire.reader.time.instant
        let beforeIdle = wire.reader.readCalls
        expectStreamIdleFailure(bounded, 500 * Duration.millisecond, wire.reader)
        /* Exactly one lower read owned the idle expiry. */
        @Expect(wire.reader.readCalls, beforeIdle + 1)
        let afterIdle = wire.reader.readCalls
        @Expect(tunnel.reader.read(one, options: IOOptions()), 0)
        /* The ordinary view reaches the same clean end of stream once. */
        @Expect(wire.reader.readCalls, afterIdle + 1)
        @Expect(wire.terminal.closeCalls + wire.terminal.abortCalls, 0)
        /* Views borrow; the original owner still terminates the tunnel once. */
        tunnel.close()
        @Expect(wire.terminal.closeCalls, 1)
    }
}
