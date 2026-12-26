/*
 * Independent consumer for the opt-in authenticated TLS protocol selection.
 *
 * It drives a foreign TLS peer (Python `ssl` + `hyper-h2` in
 * `consumer/interop/tls_alpn_interop.py`) over Linux TCP and the selected AWS-LC
 * provider. Each invocation performs exactly one handshake and one exchange:
 *
 *   main <https-url> <root.der> <hosts-file> select|h1|h2 <expected>
 *
 * `select` uses the h2-first profile `["h2", "http/1.1"]` and reports what TLS
 * selected; `h1` and `h2` are the pre-existing explicit callers. `expected` is
 * `h2`, `http/1.1` or `reject`. Exit status: 0 accepted exchange, 3 rejected
 * selection, 4 the wrong outcome.
 *
 * The peer accepts one connection and fails if a second arrives, so a fallback
 * handshake cannot pass. No certificate, private key or key log is shipped or
 * retained.
 */

package oros_tls_alpn_loopback

import oros.bytes.ByteBuffer
import oros.concurrent.spawnScoped
import oros.bytes.ByteView
import oros.http.{Http1ClientRequest, Http1MessageBody, HttpAuthenticatedSelection, HttpAdaptiveClient, HttpAdaptiveResponse,
    HttpAssemblyErrorCode, HttpAssemblyException, HttpClient, HttpCleartextAssembly, HttpClientConnection, Http2Connection,
    Http2PoolPolicy, HttpMethod, HttpOrigin, HttpProxyAuthorizationProvider, HttpProxyConfig, HttpRequestPolicy,
    HttpProxyConnectException, HttpProxyEndpoint, HttpRoute}
import oros.io.DirectReader
import oros.http.secure.{HttpAdaptiveTlsAssembly, HttpTlsProtocol, HttpTlsProtocolSelector, Http2TlsConnector,
    HttpsAssembly}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{DnsHostsFile, HostsFileResolver, NetworkEventBuffer, NetworkEventKind, NetworkObserver}
import oros.tls.{TlsCertificate, TlsCertificateChain, TlsClientContext, TlsErrorCode, TlsException, TlsProvider,
    TlsTrustPolicy}
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.convert.Parsable
import std.env.getStdOut
import std.fs.{File, FileInfo, OpenMode}
import std.net.IPAddress

/* The peer writes one regular DER file into a private per-run directory. */
private func materialBytes(path: String): Array<Byte> {
    let info = FileInfo(path)
    if (!info.isRegular() || info.size <= 0 || info.size > 262144) { throw IllegalArgumentException("bad TLS material") }
    let bytes = Array<Byte>(info.size, repeat: 0)
    let input = File(path, OpenMode.Read)
    try {
        var offset: Int64 = 0
        while (offset < bytes.size) {
            let count = input.read(bytes[offset..bytes.size])
            if (count == 0) { throw IllegalArgumentException("truncated TLS material") }
            offset += count
        }
        if (input.read(Array<Byte>(1, repeat: 0)) != 0) { throw IllegalArgumentException("TLS material grew") }
        bytes
    } finally { input.close() }
}

func clientContext(provider: TlsProvider, root: String, alpn: Array<String>,
    optional!: Bool = false): TlsClientContext {
    let trust = TlsTrustPolicy.customRoots(TlsCertificateChain([TlsCertificate(materialBytes(root))]))
    let builder = TlsClientContext.builder(provider.capabilities()).trust(trust).alpn(alpn)
    /* Only the adaptive profile may accept an absent selection. */
    if (optional) { builder.optionalAlpnSelection() }
    builder.build()
}

private func emit(text: String): Unit { getStdOut().write("${text}\n".toArray()) }

func readAll(reader: DirectReader, options: IOOptions): Array<Byte> {
    let buffer = ByteBuffer()
    let scratch = Array<Byte>(4096, repeat: 0)
    while (true) {
        let count = reader.read(scratch, options: options)
        if (count == 0) { break }
        if (count < 0 || count > scratch.size) { throw IllegalStateException("invalid body progress") }
        buffer.append(ByteView(scratch).slice(0, count))
    }
    buffer.takeArray()
}

/* One HTTP/1.1 exchange over the connection the selection produced. The owned
 * connection retires the authenticated duplex once, which is what makes the
 * peer observe a clean TLS close rather than a bare TCP FIN. */
private func exchangeHttp11(connection: HttpClientConnection, options: IOOptions): Array<Byte> {
    try {
        let response = connection.sendRequest(Http1ClientRequest(HttpMethod("GET")), options: options)
        if (response.head.status != 200) { throw IllegalStateException("unexpected HTTP/1.1 status") }
        let body = readAll(response.body, options)
        let _ = response.release(options: options)
        body
    } finally { connection.close(options: options) }
}

/* One multiplexed exchange over the connection the selection produced. */
private func exchangeHttp2(connection: Http2Connection, origin: HttpOrigin, options: IOOptions,
    finishTls!: Bool = false): Array<Byte> {
    try {
        connection.start(options: options)
        connection.awaitReady(options: options)
        let stream = connection.openRequest("GET", "https", origin.authority, origin.requestTarget,
            endStreamOnHeaders: true, options: options)
        if (stream.awaitResponse(options: options).status != 200) {
            throw IllegalStateException("unexpected HTTP/2 status")
        }
        let body = readAll(stream.reader(), options)
        stream.close(options: options)
        connection.shutdown(options: options)
        if (finishTls) { connection.finish(options: options) }
        body
    } catch (failure: Exception) { connection.abort(); throw failure }
      catch (failure: Error) { connection.abort(); throw failure }
}

private func run(url: String, root: String, hosts: String, mode: String, expected: String,
    proxy: ?HttpProxyConfig): Int64 {
    let origin = HttpOrigin.parse(url)
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HostsFileResolver(DnsHostsFile.load(path: hosts), clock: net.clock)
            let options = IOOptions().withTimeout(10 * Duration.second, net.clock)
            let offered = match (mode) {
                case "select" | "guarded" => ["h2", "http/1.1"]
                case "h2" => ["h2"]
                case "h1" => ["http/1.1"]
                /* The documented explicit-HTTP/1.1 tolerance: no ALPN offer at
                 * all, so the peer may legitimately select nothing. */
                case "h1-none" => Array<String>()
                case _ => throw IllegalArgumentException("unknown mode")
            }
            let context = clientContext(provider, root, offered, optional: mode == "select" || mode == "guarded")
            try {
                let body = match (mode) {
                    case "guarded" =>
                        let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)), proxy: proxy,
                            adaptive: Some(HttpAdaptiveTlsAssembly(provider, context)))
                        guardedExchange(route, origin, url, options)
                    case "select" =>
                        let selector = HttpTlsProtocolSelector(provider, context, net, resolver: Some(resolver))
                        let selection = selector.select(origin, options: options)
                        let label = match (selection.protocol) {
                            case HttpTlsProtocol.Http2 => "h2"
                            case HttpTlsProtocol.Http11 => "http/1.1"
                        }
                        let negotiated = match (selection.handshake.negotiatedAlpn) {
                            case Some(value) => value
                            case None => "absent"
                        }
                        /* The result names one protocol; only that owner is built. */
                        let payload = match (selection.protocol) {
                            case HttpTlsProtocol.Http2 => exchangeHttp2(selection.intoHttp2(), origin, options)
                            case HttpTlsProtocol.Http11 => exchangeHttp11(selection.intoHttp1(), options)
                        }
                        emit("PASS select protocol=${label} alpn=${negotiated} bytes=${payload.size}")
                        payload
                    case "h2" =>
                        let connector = Http2TlsConnector(provider, context, net, resolver: Some(resolver))
                        let payload = exchangeHttp2(connector.connect(origin, options: options), origin, options)
                        emit("PASS h2 alpn=${negotiatedName(provider, context)} bytes=${payload.size}")
                        payload
                    case "h1" =>
                        let assembly = HttpsAssembly(provider, context, net, resolver: Some(resolver))
                        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net), secure: Some(assembly)))
                        let payload = try {
                            let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
                            if (response.head.status != 200) { throw IllegalStateException("unexpected status") }
                            let bytes = readAll(response.body, options)
                            let _ = response.release(options: options)
                            bytes
                        } finally { client.close(options: options) }
                        emit("PASS h1 bytes=${payload.size}")
                        payload
                    case "h1-none" =>
                        let assembly = HttpsAssembly(provider, context, net, resolver: Some(resolver))
                        let client = HttpClient(HttpRoute(HttpCleartextAssembly(net), secure: Some(assembly)))
                        let payload = try {
                            let response = client.request(url, Http1ClientRequest(HttpMethod("GET")), options: options)
                            if (response.head.status != 200) { throw IllegalStateException("unexpected status") }
                            let bytes = readAll(response.body, options)
                            let _ = response.release(options: options)
                            bytes
                        } finally { client.close(options: options) }
                        emit("PASS h1-none bytes=${payload.size}")
                        payload
                    case _ => throw IllegalArgumentException("unknown mode")
                }
                if (expected == "reject") { throw IllegalStateException("a rejected selection produced a body") }
                if (body.size == 0 || body[0] != 0xa5u8) { throw IllegalStateException("unexpected payload") }
                0
            } catch (error: TlsException) {
                if (expected != "reject") {
                    emit("FAIL accepted selection raised ${error.tlsCode}")
                    return 4
                }
                emit("REJECT ${error.tlsCode}")
                3
            } catch (error: HttpProxyConnectException) {
                if (expected != "reject" || error.status != 407) { throw error }
                emit("REJECT proxy 407")
                3
            }
        } finally { net.shutdown() }
    } finally { streams.shutdown(); provider.close() }
}

private func guardedExchange(route: HttpRoute, origin: HttpOrigin, url: String, options: IOOptions): Array<Byte> {
    let selected = route.selectProtocol(url, options: options)
    let (label, body) = match (selected) {
        case HttpAuthenticatedSelection.Http2(wire) =>
            ("h2", exchangeHttp2(Http2Connection.client(wire), origin, options, finishTls: true))
        case HttpAuthenticatedSelection.Http1(wire) =>
            ("http/1.1", exchangeHttp11(HttpClientConnection(origin, wire), options))
    }
    emit("PASS guarded protocol=${label} bytes=${body.size}")
    body
}

private class FixtureProxyAuthorization <: HttpProxyAuthorizationProvider {
    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String { Some("Basic fixture-only") }
}

private func negotiatedName(provider: TlsProvider, context: TlsClientContext): String {
    /* Explicit callers are configured with one name; report the configured
     * offer so the peer log is unambiguous. */
    let offered = context.alpnProtocols()
    if (offered.size == 1) { return offered[0] }
    "multiple"
}

func consumePooled(response: HttpAdaptiveResponse, expectH2: Bool, options: IOOptions): Unit {
    let payload = match (response) {
        case HttpAdaptiveResponse.Http1(message) =>
            try {
                if (expectH2 || message.head.status != 200) { throw IllegalStateException("wrong HTTP/1 pool result") }
                readAll(message.body, options)
            } finally { message.close(options: options) }
        case HttpAdaptiveResponse.Http2(stream) =>
            try {
                if (!expectH2 || stream.awaitResponse().status != 200) { throw IllegalStateException("wrong HTTP/2 pool result") }
                readAll(stream.reader(), options)
            } finally { stream.close(options: options) }
    }
    if (payload.size != 32 || payload.any({ byte => byte != 0xa5u8 })) {
        throw IllegalStateException("adaptive pool lost the response body")
    }
}

private func verifyPoolSwitch(client: HttpAdaptiveClient, first: String, second: String, h2: Bool): Unit {
    let options = IOOptions().withTimeout(10 * Duration.second, client.clock)
    let request = Http1ClientRequest(HttpMethod("POST"), body: Some(Http1MessageBody.bytes(ByteView("abc"))))
    let response = client.request(first, request, options: options)
    let refused = try { let _ = client.request(second, request, options: options); false }
        catch (failure: HttpAssemblyException) {
            match (failure.code) {
                case HttpAssemblyErrorCode.OneShotBodyReused => true
                case _ => false
            }
        }
    if (!refused) { throw IllegalStateException("one-shot request was opened a second time") }
    let next = Http1ClientRequest(HttpMethod("POST"), body: Some(Http1MessageBody.bytes(ByteView("def"))))
    if (client.requestSnapshot().isSome()) {
        try {
            let _ = client.request("http://example.test/", next, options: options)
            throw IllegalStateException("adaptive client accepted a cleartext origin")
        } catch (failure: HttpAssemblyException) {
            if (let HttpAssemblyErrorCode.InvalidOrigin <- failure.code) { () } else { throw failure }
        }
    }
    let full = try { let _ = client.request(second, next, options: options); false }
        catch (failure: IOException) { failure.kind == IOErrorKind.Busy && failure.transferred == 0 }
    if (!full || client.observationSnapshot().streamLeases != 1) {
        throw IllegalStateException("a different protocol acquired a second physical slot")
    }
    if (let Some(snapshot) <- client.requestSnapshot()) {
        if (snapshot.activeRequests != 1 || snapshot.owners != 1 || snapshot.rejectedRequests != 1) {
            throw IllegalStateException("the held response did not own the logical slot")
        }
    }
    consumePooled(response, h2, options)
    consumePooled(client.request(second, next, options: options), !h2, options)
    client.retire(options: options)
    emit("PASS adaptive TCP slot=1 cross-protocol=true no-replay=true payloads=abc/def")
}

private func verifyRequestAccounting(client: HttpAdaptiveClient, events: NetworkEventBuffer): Unit {
    let snapshot = client.requestSnapshot().getOrThrow()
    if (!snapshot.isSealed || snapshot.activeRequests != 0 || snapshot.owners != 0 ||
        snapshot.highWaterRequests != 1 || snapshot.queuedRequests != 0 || snapshot.rejectedRequests != 1) {
        throw IllegalStateException("adaptive request accounting did not settle")
    }
    var calls = 0
    var bodies = 0
    var attempts = 0
    for (event in events.drain()) {
        if (event.requestId.isNone()) { throw IllegalStateException("missing request correlation") }
        match (event.kind) {
            case NetworkEventKind.RequestCompleted => calls++
            case NetworkEventKind.AttemptStarted => attempts++
            case NetworkEventKind.BodyCompleted => bodies++
            case _ => ()
        }
    }
    if (calls != 3 || bodies != 2 || attempts != 2) {
        throw IllegalStateException("the refused request reached an attempt or a body")
    }
    emit("PASS adaptive request budget=1 attempts=2 bodies=2 rejected=1")
}

private func validateAdaptivePool(args: Array<String>): Int64 {
    let provider = openAwsLcProvider()
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let resolver = HostsFileResolver(DnsHostsFile.load(path: args[2]), clock: net.clock)
            let context = clientContext(provider, args[1], ["h2", "http/1.1"], optional: true)
            let route = HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver)),
                adaptive: Some(HttpAdaptiveTlsAssembly(provider, context)))
            let slots = if (args[3] == "pool-retry" && args[4] == "idle-h1") { 2 } else { 1 }
            let events = NetworkEventBuffer()
            let physical = Http2PoolPolicy(maximumConnections: slots, maximumConnectionsPerOrigin: slots, maximumWaiters: 0)
            let policy = if (args[3] == "request-cross") {
                Http2PoolPolicy(HttpRequestPolicy(maximumRequests: 1, maximumRequestsPerOrigin: 1,
                    maximumOwners: 1, maximumWaiters: 0, observer: Some(NetworkObserver(events))), base: physical)
            } else { physical }
            let client = HttpAdaptiveClient(route, policy: policy)
            try {
                if (args[3] == "pool-retry") { verifyAdaptiveRetry(client, args[0], args[4]) }
                else { verifyPoolSwitch(client, args[0], args[5], args[4] == "h2") }
                if (args[3] == "request-cross") { verifyRequestAccounting(client, events) }
            }
            finally { client.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown(); provider.close() }
    0
}

main(args: Array<String>): Int64 {
    if (args.size == 6 && args[0] == "--resolver-generation") {
        spawnScoped { runAdaptiveResolverLab(args[1], args[2..6].map({ port => UInt16.parse(port) })) }.await()
        emit("PASS adaptive resolver generation")
        return 0
    }
    /* Prepared-profile modes keep their own dispatch; the existing modes below
     * are unchanged. */
    if (args.size > 0 && (args[0] == "--profile" || args[0] == "--profile-tickets")) {
        return routeProfileDispatch(args)
    }
    if (args.size != 5 && args.size != 6) {
        eprintln("usage: main <https-url> <root.der> <hosts-file> select|guarded|h1|h1-none|h2 expected [proxy-port]")
        return 2
    }
    if (args.size == 6 && (args[3] == "pool-cross" || args[3] == "request-cross")) {
        return spawnScoped({ => validateAdaptivePool(args) }).await()
    }
    if (args.size == 5 && args[3] == "pool-retry") { return spawnScoped({ => validateAdaptivePool(args) }).await() }
    let proxy = if (args.size == 6) {
        let endpoint = HttpOrigin.parse("http://127.0.0.1:${args[5]}/")
        Some(HttpProxyConfig(HttpProxyEndpoint.address(IPAddress.parse(endpoint.endpointHost), UInt16(endpoint.port)),
            authorizationProvider: Some(FixtureProxyAuthorization())))
    } else { None<HttpProxyConfig> }
    spawnScoped { run(args[0], args[1], args[2], args[3], args[4], proxy) }.await()
}
