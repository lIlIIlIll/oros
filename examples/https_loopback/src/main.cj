package oros_https_loopback_example

import oros.bytes.{ByteBuffer, ByteView}
import oros.crypto.{SecureRandom, Sha256Digest}
import oros.encoding.hexEncode
import oros_linux.net.{LinuxDnsTransactionIds, LinuxSecureRandom}
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1TruncatedMessage, HttpCleartextAssembly,
    HttpClient, HttpDnsRoute, HttpHeaders, HttpMethod, HttpOrigin, HttpRoute}
import oros.http.{WebSocketUrl, WebSocketOpcode, WebSocketFrame, WebSocketException, WebSocketErrorCode, connectWebSocket}
import oros.http.secure.{Http2TlsConnector, HttpsAssembly}
import oros.http.sse.{SseSession, SseSessionPolicy}
import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, NetworkTimeoutPolicy, TcpDialer, TcpRacePolicy}
import oros.tls.{TlsCapabilities, TlsCertificate, TlsCertificateChain, TlsClientContext, TlsErrorCode, TlsException,
    TlsHandshakeStep, TlsProvider, TlsReferenceIdentity, TlsSecurityProfile, TlsSubjectPublicKeyPin,
    TlsSystemTrustSource, TlsTrustPolicy}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros_awslc.openAwsLcProvider
import oros_awslc.websocket.AwsLcWebSocketCrypto
import std.env.{getStdIn, getStdOut}

func trustPolicy(path: String, mode: String, extra: ?String): TlsTrustPolicy {
    if (mode == "pin") { return TlsTrustPolicy.pinnedPublicKeys([TlsSubjectPublicKeyPin(materialBytes(path))]) }
    if (mode == "der") { return TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(path))])) }
    let source = match (mode) {
        case "bundle" => TlsSystemTrustSource.caBundle(path)
        case "directory" => TlsSystemTrustSource.hashedDirectory(path)
        case _ => throw IllegalArgumentException("unknown trust source")
    }
    match (extra) {
        case Some(other) => TlsTrustPolicy.systemPlusCustomRoots(source, TlsCertificateChain([TlsCertificate(materialBytes(other))]))
        case None => TlsTrustPolicy.systemSnapshot(source)
    }
}

func clientContext(provider: TlsProvider, trust: TlsTrustPolicy, alpn: Array<String>): TlsClientContext {
    let capabilities = TlsCapabilities.fromManifest(provider.manifest(), systemTrustAvailable: trust.systemSource().isSome())
    TlsClientContext.builder(capabilities).trust(trust).alpn(alpn).build()
}

private func verifyCrypto(): Unit {
    let entropy: SecureRandom = LinuxSecureRandom()
    if (entropy.randomBytes(256).size != 256 || !entropy.randomBytes(0).isEmpty()) {
        throw IllegalStateException("wrong Linux entropy size")
    }
    try {
        LinuxDnsTransactionIds(path: "/dev/null").next()
        throw IllegalArgumentException("accepted empty entropy")
    } catch (_: IllegalStateException) { () }
    let provider = openAwsLcProvider()
    try {
        let digest = (provider as Sha256Digest).getOrThrow()
        if (hexEncode(ByteView(digest.sha256(Array<Byte>()))) !=
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ||
            hexEncode(ByteView(digest.sha256("abc".toArray()))) !=
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ||
            provider.randomBytes(16).size != 16 ||
            AwsLcWebSocketCrypto().sha1Base64("abc".toArray()) != "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=") {
            throw IllegalStateException("provider vector mismatch")
        }
    } finally { provider.close() }
    try {
        provider.randomBytes(0)
        throw IllegalStateException("closed provider supplied entropy")
    } catch (e: TlsException) {
        if (e.tlsCode != TlsErrorCode.Closed) { throw e }
    }
}

// Wirestack src/internal/tls_engine/engine_pump_test.cj (d496a242, Apache-2.0).
// The initial record must be emitted without opening a socket.
private func verifyClientHello(pin: String): Unit {
    let provider = openAwsLcProvider()
    try {
        let trust = trustPolicy(pin, "pin", None<String>)
        for (profile in [TlsSecurityProfile.Modern, TlsSecurityProfile.StrictTls13]) {
            let context = TlsClientContext.builder(provider.capabilities()).securityProfile(profile).trust(trust).build()
            let engine = provider.createClientEngine(context, TlsReferenceIdentity.dns("peer.example.test"),
                serverName: Some("peer.example.test"), peerPort: None<UInt16>)
            try {
                match (engine.handshakeStep()) {
                    case TlsHandshakeStep.WantRead => ()
                    case _ => throw IllegalStateException("initial client flight did not request peer input")
                }
                let pending = engine.pendingCiphertext()
                let bytes = Array<Byte>(4096, repeat: 0)
                let count = engine.drainCiphertext(bytes)
                if (count <= 5 || count != pending || bytes[0] != 22u8 || bytes[5] != 1u8) {
                    throw IllegalStateException("missing TLS ClientHello record")
                }
            } finally { engine.close() }
        }
    } finally { provider.close() }
}

main(args: Array<String>): Int64 {
    if (args.size == 2 && args[0] == "--client-hello") {
        verifyClientHello(args[1])
        println("PASS client-hello modern strict13 pinned")
        return 0
    }
    if (args == ["--crypto"]) {
        verifyCrypto()
        println("PASS crypto")
        return 0
    }
    if (args.size == 6 && args[0] == "--h2-opening") {
        spawnScoped { runH2TlsOpening(args[1], (args[2], args[3]), args[4], args[5]) }.await()
        return 0
    }
    if (args.size == 4 && args[0] == "--http1-stage") {
        spawnScoped { runHttp1Stages(args[1], args[2], args[3]) }.await()
        return 0
    }
    if (args.size == 5 && args[0] == "--h2-route-budget") {
        let provider = openAwsLcProvider()
        try {
            let context = clientContext(provider, trustPolicy(args[4], "der", None<String>), ["h2"])
            spawnScoped { runRouteBudget(provider, context, args[1], args[2], args[3]) }.await()
            return 0
        } finally { provider.close() }
    }
    if (args.size == 4 && args[0] == "--h2-pool") {
        let provider = openAwsLcProvider()
        try {
            let context = clientContext(provider, trustPolicy(args[3], "der", None<String>), ["h2"])
            let proxy = if (args[2] == "direct") { None<UInt16> } else {
                Some(UInt16(HttpOrigin.parse("http://proxy.example.test:" + args[2] + "/").port))
            }
            spawnScoped { runH2TlsPool(provider, context, args[1], proxy) }.await()
            return 0
        } finally { provider.close() }
    }
    if (args.size == 4 && (args[0] == "--https-proxy" || args[0] == "--wss-proxy")) {
        let provider = openAwsLcProvider()
        try {
            let trust = trustPolicy(args[3], "der", None<String>)
            let context = clientContext(provider, trust, ["http/1.1"])
            let proxy = HttpOrigin.parse("http://proxy.example.test:" + args[2] + "/")
            spawnScoped {
                if (args[0] == "--wss-proxy") { runWssProxy(provider, context, args[1], UInt16(proxy.port)) }
                else { runTlsProxy(provider, context, args[1], UInt16(proxy.port)) }
            }.await()
            return 0
        } finally { provider.close() }
    }
    if (args.size == 8 && args[0] == "--serve-routes") { return serveRoutes(args) }
    if (args.size == 4 && args[0] == "--check-binding") { return checkBinding(args[1], args[2], args[3]) }
    if (args.size == 4 && args[0] == "--serve-tickets") { return serveTickets(args[1], args[2], args[3]) }
    if (args.size == 4 && args[0] == "--serve-rotating") { return serveRotatingTls(args[1], args[2], args[3]) }
    if (args.size == 4 && (args[0] == "--serve-outbound-budget" || args[0] == "--serve-inbound-budget")) {
        return serveHttp2Budget(args[1], args[2], args[3], args[0] == "--serve-inbound-budget")
    }
    if (args.size == 4 && args[0] == "--serve-rotation-sole-slot") {
        return serveRotatingTls(args[1], args[2], args[3], maximumConnections: 1)
    }
    if (args.size == 4 && (args[0] == "--race-close-first" || args[0] == "--race-publish-first")) {
        return qualifyServerPublicationRace(args[1], args[2], args[3], args[0] == "--race-publish-first")
    }
    if (args.size == 6 && (args[0] == "--client-tls-publication" || args[0] == "--client-tls-race")) {
        return clientTlsPublicationMain(args)
    }
    if (args.size == 4 && args[0] == "--client-tickets") {
        spawnScoped { clientTickets(args[1], args[2], args[3]) }.await()
        return 0
    }
    if (args.size == 4 && let Some(mode) <- mutualTlsMode(args[0])) {
        return serveMutualTls(args[1], args[2], args[3], mode)
    }
    if (args.size >= 3 && args.size <= 4 && args[0] == "--check-trust") {
        let provider = openAwsLcProvider()
        try {
            let extra = if (args.size == 4) { Some(args[3]) } else { None<String> }
            let ctx = clientContext(provider, trustPolicy(args[2], args[1], extra), ["http/1.1"])
            let engine = provider.createClientEngine(ctx, TlsReferenceIdentity.dns("example.test"),
                serverName: None<String>, peerPort: None<UInt16>)
            engine.close()
            return 0
        } catch (error: TlsException) { eprintln("REJECT TRUST ${error.tlsCode}"); return 3 }
        finally { provider.close() }
    }
    if (args.size < 4 || args.size > 6) { return 2 }
    let alpn = match (args[3]) {
        case "race:clear" => "clear"
        case "race:h1" => "http/1.1"
        case "race:h2" => "h2"
        case _ => args[3]
    }
    let wss = alpn == "wss" || alpn == "wss-deadline" || alpn == "wss-cancel"
    let racing = alpn != args[3]
    let secure = if (wss) { WebSocketUrl.parse(args[0]).origin.isSecure } else { HttpOrigin.parse(args[0]).isSecure }
    if (secure == (alpn == "clear") || (!wss && alpn != "http/1.1" && alpn != "h2" && alpn != "none" && !(racing && alpn == "clear"))) {
        eprintln("usage: main url roots hosts-file http/1.1|h2|none|wss|race:clear|race:h1|race:h2 [der|bundle|directory|pin [extra.der]]")
        return 2
    }
    try {
        let mode = if (args.size > 4) { args[4] } else { "der" }
        let extra = if (args.size == 6) { Some(args[5]) } else { None<String> }
        let hold = mode == "capture-bundle"
        let trust = trustPolicy(args[1], if (hold) { "bundle" } else { mode }, extra)
        if (hold) {
            eprintln("CAPTURED")
            let permit = Array<Byte>(1, repeat: 0)
            if (getStdIn().read(permit) != 1 || permit[0] != b'1') { throw IllegalStateException("capture not released") }
        }
        spawnScoped { fetch(args[0], trust, DnsHostsFile.load(path: args[2]), alpn, racing) }.await()
        0
    } catch (error: TlsException) {
        match (error.tlsCode) {
            case TlsErrorCode.CertificateUntrusted => eprintln("TLS certificate untrusted")
            case TlsErrorCode.IdentityMismatch => eprintln("TLS identity mismatch")
            case TlsErrorCode.NoSharedAlpn => eprintln("TLS no shared ALPN")
            case _ => eprintln(error.message)
        }
        3
    } catch (error: WebSocketException) {
        if (error.code != WebSocketErrorCode.TransportFailure) { throw error }
        match (error.cause.getOrThrow() as IOException) {
            case Some(io) =>
                if (let Some(tls) <- (io as TlsException)) { eprintln("WSS transport ${tls.tlsCode} ${io.transferred}") }
                else { eprintln("WSS transport ${io.kind} ${io.transferred}") }
            case None => throw error
        }
        3
    }
}

private func fetch(url: String, trust: TlsTrustPolicy, hosts: DnsHostsFile, alpn: String, racing: Bool): Unit {
    let provider = openAwsLcProvider()
    try {
        let wss = alpn.startsWith("wss")
        let offered = if (alpn == "none" || alpn == "clear") { Array<String>() } else if (wss) { ["http/1.1"] } else { [alpn] }
        let context = clientContext(provider, trust, offered)
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            let probe = if (racing) { Some(RacingRouteDialer(net)) } else { None<RacingRouteDialer> }
            try {
                let resolver = HostsFileResolver(hosts, clock: net.clock)
                let race = if (racing) { Some(TcpRacePolicy(attemptDelay: Duration.Zero, maximumAttempts: 2)) } else { None<TcpRacePolicy> }
                let dialer: TcpDialer = match (probe) { case Some(value) => value; case None => net }
                let observer = probe.map { witness => witness.observer }
                let options = IOOptions().withTimeout(8 * Duration.second, net.clock)
                if (alpn == "clear") {
                    let clear = HttpCleartextAssembly(dialer, NetworkTimeoutPolicy(), resolver: Some(resolver),
                        race: race, observer: observer)
                    fetchHttp1(HttpClient(HttpRoute(clear)), url, options)
                    return
                }
                if (alpn == "h2") {
                    let connector = Http2TlsConnector(provider, context, dialer, resolver: Some(resolver), race: race,
                        observer: observer)
                    fetchMultiplexed(connector, HttpOrigin.parse(url), options)
                    return
                }
                if (wss) {
                    let secure = HttpsAssembly(provider, context, dialer, resolver: Some(resolver), race: race, observer: observer)
                    fetchWebSocket(HttpRoute(HttpCleartextAssembly(net), secure: Some(secure)),
                        WebSocketUrl.parse(url), options, alpn)
                } else {
                    let secure = HttpsAssembly(provider, context, dialer)
                    let clear = HttpCleartextAssembly(dialer, NetworkTimeoutPolicy(), race: race, observer: observer)
                    let route = HttpRoute(clear, secure: Some(secure)).withResolver(resolver, side: HttpDnsRoute.Origin)
                    fetchHttp1(HttpClient(route), url, options)
                }
            } finally {
                try { if (let Some(witness) <- probe) { witness.checkBothAttempts() } }
                finally { net.shutdown() }
            }
        } finally { streams.shutdown() }
    } finally { provider.close() }
}

func fetchWebSocket(route: HttpRoute, url: WebSocketUrl, options: IOOptions, mode: String): Unit {
    let crypto = AwsLcWebSocketCrypto()
    if (crypto.sha1Base64("dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11".toArray()) != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" ||
        crypto.sha1Base64(Array<Byte>()) != "2jmj7l5rSw0yVb/vlWAYkK/YBwk=" || crypto.randomBytes(0).size != 0) {
        throw IllegalStateException("AWS-LC failed RFC 6455 handshake vector")
    }
    let session = connectWebSocket(route, url, crypto, protocols: ["chat"], options: options)
    try {
        let frame = session.receive(options: options)
        if (session.subProtocol != Some("chat") || frame.opcode != WebSocketOpcode.Binary || frame.payload != [0u8, 255u8, 42u8]) {
            throw IllegalStateException("WSS negotiation or binary payload mismatch")
        }
        session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: frame.payload), options: options)
        let close = if (mode == "wss-deadline") {
            session.receive(options: options.withTimeout(Duration.millisecond * 850, session.clock))
        } else if (mode == "wss-cancel") {
            let stop = CancellationSource()
            let trigger = spawnScoped {
                let permit = Array<Byte>(1, repeat: 0)
                if (getStdIn().read(permit) != 1 || permit[0] != b'1') { throw IllegalStateException("missing peer cancel trigger") }
                stop.cancel()
            }
            try { session.receive(options: IOOptions(token: stop.token, deadline: options.deadline)) }
            finally { trigger.await() }
        } else { session.receive(options: options) }
        if (close.opcode != WebSocketOpcode.Close || close.payload != [3u8,232u8]) { throw IllegalStateException("missing normal peer close") }
    } finally { session.close() }
    getStdOut().write("PASS wss\n".toArray())
}

private func fetchHttp1(client: HttpClient, url: String, options: IOOptions): Unit {
    let target = HttpOrigin.parse(url).requestTarget
    if (target.startsWith("/cutoff/")) {
        verifyCutoff(client, url, target, options)
        return
    }
    if (target.startsWith("/sse-cutoff/")) {
        verifySseCutoff(client, url, target, options)
        return
    }
    try {
        let expect = target == "/expect" || target == "/expect-rejected"
        let request = if (expect) {
            Http1ClientRequest(HttpMethod("POST"), 250 * Duration.millisecond,
                headers: HttpHeaders.builder().add("Expect", "100-continue").build(),
                body: Some(Http1MessageBody.bytes(ByteView("data"))))
        } else { Http1ClientRequest(HttpMethod("GET")) }
        let response = client.request(url, request, options: options)
        let expected = if (target == "/expect-rejected") { 417u16 } else { 200u16 }
        if (response.head.status != expected) { throw IllegalStateException("unexpected HTTP status") }
        let bytes = ByteBuffer()
        let buf = Array<Byte>(4096, repeat: 0)
        while (true) {
            let count = response.body.read(buf, options: options)
            if (count == 0) { break }
            if (bytes.length + count > 1048576) { throw IllegalStateException("body too large") }
            bytes.append(ByteView(buf).slice(0, count))
        }
        response.release(options: options)
        getStdOut().write(bytes.takeArray())
    } finally { client.close(options: options) }
}

private func verifyCutoff(client: HttpClient, url: String, target: String, options: IOOptions): Unit {
    try {
        let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
        let prefix = Array<Byte>(2, repeat: b'X')
        if (response.head.status != 200 || response.body.read(prefix, options: options) != 2 ||
            prefix != [b'a', b'b']) { throw IllegalStateException("HTTPS lost its verified body prefix") }
        getStdOut().write("PREFIX\n".toArray())
        let next = Array<Byte>(2, repeat: b'X')
        try {
            let _ = response.body.read(next, options: options)
            throw IllegalStateException("Incomplete HTTPS body ended without a failure")
        } catch (error: IOException) {
            if (next != [b'X', b'X'] || error.transferred != 0 || response.body.bodyBytesRead != 2) { throw error }
            match (target) {
                case "/cutoff/reset" =>
                    if (error.kind != IOErrorKind.Other || error.failureReason != Some(IOFailureReason.SocketReset) ||
                        error.nativeStatus != 104 || error is TlsException || error is Http1TruncatedMessage) { throw error }
                    let causes = error.causes
                    if (causes.size != 1) { throw error }
                    let raw = (causes[0] as IOException).getOrThrow()
                    if (raw.failureReason != error.failureReason || raw.transferred != 0 || raw.nativeStatus != 104) {
                        throw error
                    }
                case "/cutoff/unclean" =>
                    let typed = (error as TlsException).getOrThrow()
                    if (typed.tlsCode != TlsErrorCode.PeerClosedWithoutCloseNotify ||
                        typed.kind != IOErrorKind.UnexpectedEof || typed.failureReason.isSome()) { throw error }
                case "/cutoff/clean" =>
                    if (!(error is Http1TruncatedMessage) || error.kind != IOErrorKind.UnexpectedEof ||
                        error.failureReason.isSome()) { throw error }
                case _ => throw error
            }
        }
        response.abort()
    } finally { client.close(options: options) }
    getStdOut().write("PASS cutoff\n".toArray())
}

private func verifySseCutoff(client: HttpClient, url: String, target: String, options: IOOptions): Unit {
    let delay = 2 * Duration.millisecond
    let policy = SseSessionPolicy(maximumReconnects: 1, initialRetryDelay: delay, minimumRetryDelay: delay, jitterPermille: 0)
    let session = SseSession.eventSource(client, url, policy: policy, options: options)
    try {
        let first = session.receive().getOrThrow()
        if (first.data != "first" || first.lastEventId != "tls-1") {
            throw IllegalStateException("HTTPS SSE lost first event")
        }
        getStdOut().write("SSE FIRST\n".toArray())
        if (target == "/sse-cutoff/unclean") {
            try {
                let _ = session.receive()
                throw IllegalStateException("TLS without close_notify resumed a GET")
            } catch (error: TlsException) {
                if (error.tlsCode != TlsErrorCode.PeerClosedWithoutCloseNotify || session.reconnectCount != 0) { throw error }
            }
        } else {
            let second = session.receive().getOrThrow()
            if (second.data != "second" || second.lastEventId != "tls-1" || session.reconnectCount != 1) {
                throw IllegalStateException("HTTPS SSE lost response boundary or cursor")
            }
            let cause = (session.lastFailure.getOrThrow() as IOException).getOrThrow()
            if (target == "/sse-cutoff/reset") {
                if (cause.failureReason != Some(IOFailureReason.SocketReset) || cause.nativeStatus != 104) { throw cause }
            } else if (!(cause is Http1TruncatedMessage)) { throw cause }
        }
    } finally {
        try { session.close() } finally { client.close(options: options) }
    }
    getStdOut().write("PASS SSE cutoff\n".toArray())
}

private func clientTickets(url: String, secondPort: String, ca: String): Unit {
    let provider = openAwsLcProvider(enableClientSessions: true)
    try {
        let trust = trustPolicy(ca, "der", None<String>)
        let original = clientContext(provider, trust, ["http/1.1"])
        let replacement = clientContext(provider, trust, ["http/1.1"])
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                for (i in 0..6) {
                    let ctx = if (i == 2) { replacement } else { original }
                    let secure = HttpsAssembly(provider, ctx, net)
                    let client = HttpClient(HttpRoute(HttpCleartextAssembly(net), secure: Some(secure)))
                    fetchHttp1(client, if (i == 4) { secondPort } else { url }, IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second)))
                }
                for (enabled in [true, false]) {
                    let separate = openAwsLcProvider(enableClientSessions: enabled)
                    try {
                        let owned = clientContext(separate, trust, ["http/1.1"])
                        let secure = HttpsAssembly(separate, owned, net)
                        let count = if (enabled) { 1 } else { 2 }
                        for (_ in 0..count) {
                            fetchHttp1(HttpClient(HttpRoute(HttpCleartextAssembly(net), secure: Some(secure))), url,
                                IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second)))
                        }
                    } finally { separate.close() }
                }
                for (i in 9..12) {
                    rawClientTicket(net, provider, original, UInt16(HttpOrigin.parse(url).port), i)
                }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    } finally { provider.close() }
}

private func fetchMultiplexed(connector: Http2TlsConnector, origin: HttpOrigin, options: IOOptions): Unit {
    let h2 = connector.connect(origin, options: options)
    try {
        h2.start(options: options)
        h2.awaitReady(options: options)
        let first = h2.openRequest("GET", "https", origin.authority, "/reset", endStreamOnHeaders: true, options: options)
        let body = h2.openRequest("GET", "https", origin.authority, "/binary", endStreamOnHeaders: true, options: options)
        let byte = Array<Byte>(1, repeat: 0)
        try {
            let _ = first.reader().read(byte, options: options)
            throw IllegalStateException("expected isolated H2 stream reset")
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.BrokenPipe || error.transferred != 0) { throw error }
        }
        if (body.awaitResponse(options: options).status != 200) { throw IllegalStateException("unexpected H2 status") }
        let reader = body.reader()
        let payload = ByteBuffer()
        let buffer = Array<Byte>(1024, repeat: 0)
        while (true) {
            let count = reader.read(buffer, options: options)
            if (count == 0) { break }
            if (count + payload.length > 1048576) { throw IllegalStateException("body too large") }
            payload.append(ByteView(buffer).slice(0, count))
        }
        h2.shutdown(options: options)
        getStdOut().write(payload.takeArray())
    } catch (error: Exception) { h2.abort(); throw error }
      catch (error: Error) { h2.abort(); throw error }
    finally { h2.finish(options: options) }
}