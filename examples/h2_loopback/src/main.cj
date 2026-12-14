package oros_h2_loopback

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{Http2Client, Http2ConnectResult, Http2ConnectTarget, Http2Connection, Http2HealthPolicy,
    Http2PoolPolicy, Http2PushReception, Http2ServerConfiguration, Http2Stream, Http2WriteState, HttpCleartextAssembly,
    HttpDuplex, HttpRoute,
    WebSocketFrame, WebSocketOpcode, acceptWebSocket, pushHttp2}
import oros.io.{IOErrorKind, IOException, IOOptions, readExactDirect, writeAllDirect}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.env.{getStdIn, getStdOut}
import std.net.IPSocketAddress
import std.convert.Parsable

func requireBody(stream: Http2Stream, status: Int64, expected: Array<Byte>, options: IOOptions): Unit {
    if (stream.awaitResponse(options: options).status != status) { throw IllegalStateException("unexpected status") }
    let body = stream.reader()
    let buf = Array<Byte>(2, repeat: 0xacu8)
    var offset: Int64 = 0
    while (true) {
        let count = body.read(buf, options: options)
        if (count == 0) { break }
        if (offset + count > expected.size) { throw IllegalStateException("oversized h2 body") }
        for (i in 0..count) {
            if (buf[i] != expected[offset + i]) { throw IllegalStateException("incorrect h2 body") }
        }
        offset += count
    }
    if (offset != expected.size) { throw IllegalStateException("truncated h2 body") }
}

main(args: Array<String>): Int64 {
    if (args.size == 3 && args[0] == "resolver-upload") {
        runResolverUploadCase(UInt16.parse(args[2]), args[1])
        println("PASS resolver upload ${args[1]}")
        return 0
    }
    if (args.size == 4 && args[0] == "opening") {
        return spawnScoped { qualifyH2Opening(args[1], args[2], args[3]) }.await()
    }
    let rollback = args.size == 2 && args[0] == "rollback"
    let window = args.size == 2 && args[0] == "window"
    let drain = args.size == 2 && args[0] == "drain"
    let remoteDrain = args.size == 2 && args[0] == "peer-drain"
    let pooled = args.size == 2 && args[0] == "pool"
    let gracefulGeneration = args.size == 2 && args[0] == "generation-graceful"
    let securityGeneration = args.size == 2 && args[0] == "generation-security"
    let poolFault = args.size == 2 && args[0] == "pool-close-fault"
    let health = args.size == 2 && args[0] == "health"
    let tunnel = args.size == 2 && args[0] == "connect"
    let push = args.size == 2 && args[0] == "push"
    let retry = args.size == 2 && args[0].startsWith("retry-")
    let websocketAuthority = args.size == 2 && args[0] == "websocket-authority"
    let outboundBudget = args.size == 3 && args[0] == "outbound-budget"
    let inboundBudget = args.size == 3 && args[0] == "inbound-budget"
    let resolverGeneration = args.size == 3 && args[0] == "resolver-generation"
    if (!rollback && !window && !drain && !remoteDrain && !pooled && !poolFault &&
        !health && !tunnel && !push && !gracefulGeneration && !securityGeneration && !retry &&
        !websocketAuthority && !outboundBudget && !inboundBudget && !resolverGeneration && args.size != 1) {
        return 2
    }
    if (let Some(mode) <- h2FixtureServerMode(args[0])) {
        spawnScoped { serveRequests(mode) }.await()
        return 0
    }
    var port: Int64 = 0
    for (b in args[args.size - 1].toArray()) {
        if (b < 48 || b > 57) { return 2 }
        port = port * 10 + Int64(b) - 48
        if (port > 65535) { return 2 }
    }
    if (port == 0) { return 2 }
    let poolPort = UInt16(port)
    let endpoint = IPSocketAddress("127.0.0.1", UInt16(port))
    let authority = "127.0.0.1:${port}"
    spawnScoped {
        let streams = LinuxStreamEngine()
        try {
            let net = LinuxNetworkEngine(streams: streams)
            try {
                let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                if (outboundBudget) {
                    qualifySharedOutbound(HttpCleartextAssembly(net), "http://127.0.0.1:${args[1]}",
                        "http://${authority}", options)
                    return
                }
                if (inboundBudget) {
                    qualifySharedInbound(HttpCleartextAssembly(net), "http://127.0.0.1:${args[1]}",
                        "http://${authority}", options)
                    return
                }
                if (resolverGeneration) {
                    qualifyResolverGeneration(net, UInt16.parse(args[1]), poolPort, options)
                    return
                }
                if (pooled) { checkPool(net, poolPort, options); return }
                if (retry && (args[0] == "retry-pre-upload" || args[0] == "retry-pre-upload-disabled")) {
                    qualifyH2BeforeUpload(HttpCleartextAssembly(net), "http://${authority}",
                        args[0] == "retry-pre-upload", options)
                    return
                }
                if (retry && args[0].startsWith("retry-late-")) {
                    qualifyH2LateUpload(HttpCleartextAssembly(net), "http://${authority}",
                        args[0].removePrefix("retry-late-"), options)
                    return
                }
                if (retry) {
                    let client = Http2Client(HttpRoute(HttpCleartextAssembly(net)), policy:
                        Http2PoolPolicy(maximumConnections: 2, maximumConnectionsPerOrigin: 2, maximumWaiters: 1))
                    try { checkH2Retry(client, "http://${authority}", args[0].removePrefix("retry-"), options) }
                    finally { client.close() }
                    return
                }
                if (gracefulGeneration || securityGeneration) {
                    qualifyH2Generation(net, "http://${authority}", securityGeneration, options)
                    return
                }
                if (poolFault) { checkPoolCloseFault(net, poolPort, options); return }
                if (tunnel) { checkH2Tunnels(net, authority, options); return }
                let tcp = net.connect(endpoint, options: options)
                let h2 = Http2Connection.client(HttpDuplex.of(tcp.views.direct), healthPolicy:
                    if (health) { Some(Http2HealthPolicy(idleTimeout: Duration.nanosecond)) } else { None<Http2HealthPolicy> },
                    pushReception: if (push) { Some(Http2PushReception({ head, _ => head.path == "/pushed" })) }
                        else { None<Http2PushReception> })
                try {
                    if (drain) {
                        let bootstrap = CancellationSource()
                        h2.start(options: IOOptions(token: bootstrap.token, deadline: options.deadline))
                        h2.awaitReady(options: options)
                        bootstrap.cancel()
                    } else {
                        h2.start(options: options)
                        h2.awaitReady(options: options)
                    }
                    if (rollback) {
                        checkRollback(h2, authority, options)
                    } else if (window) {
                        checkWindow(h2, authority, options)
                    } else if (drain) {
                        checkDrain(h2, authority, options)
                    } else if (remoteDrain) {
                        checkPeerDrain(h2, authority, options)
                    } else if (health) {
                        checkHealth(h2, authority, options)
                    } else if (push) {
                        receiveH2Push(h2, authority, options)
                    } else if (websocketAuthority) {
                        checkWebSocketAuthority(h2, options)
                    } else {
                        checkMultiplexed(h2, authority, options)
                    }
                    h2.shutdown(options: options)
                } catch (error: Exception) { h2.abort(); throw error }
                  catch (error: Error) { h2.abort(); throw error }
                finally { h2.finish(options: options) }
            } finally { net.shutdown() }
        } finally { streams.shutdown() }
    }.await()
    println(if (drain) { "PASS h2c local drain" } else if (window) { "PASS h2c window" }
        else if (remoteDrain) { "PASS h2c peer drain" }
        else if (pooled) { "PASS h2c pool" }
        else if (gracefulGeneration || securityGeneration) { "PASS h2c ${args[0]}" }
        else if (retry) { "PASS h2c ${args[0]}" }
        else if (poolFault) { "PASS h2c pool-close-fault" }
        else if (health) { "PASS h2c health" }
        else if (tunnel) { "PASS h2c logical CONNECT" }
        else if (push) { "PASS h2c received Push" }
        else if (websocketAuthority) { "PASS h2c websocket authority" }
        else if (outboundBudget) { "PASS h2c shared outbound budget" }
        else if (inboundBudget) { "PASS h2c shared inbound budget" }
        else if (resolverGeneration) { "PASS h2c resolver generation" }
        else if (rollback) { "PASS h2c admission rollback" } else { "PASS h2c four streams" })
    0
}

private func receiveH2Push(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    let parent = h2.openRequest("GET", "http", authority, "/parent", endStreamOnHeaders: true, options: options)
    let other = h2.openRequest("GET", "http", authority, "/sibling", endStreamOnHeaders: true, options: options)
    requireBody(parent, 200, "parent".toArray(), options)
    parent.close(options: options)
    let mailbox = parent.pushes.getOrThrow()
    let pushed = mailbox.receive(options: options).getOrThrow()
    try {
        let body = Array<Byte>(2, repeat: 0u8)
        readExactDirect(pushed, body, options: options)
        if (pushed.id.value != 4u32 || pushed.request.path != "/pushed" || pushed.response.status != 200 ||
            body != [0xffu8, 0x00u8] || pushed.read(Array<Byte>(1, repeat: 0u8), options: options) != 0) {
            throw IllegalStateException("wrong pushed response")
        }
        if (mailbox.receive(options: options).isSome()) { throw IllegalStateException("unexpected second push") }
        requireBody(other, 204, [], options)
        other.close(options: options)
    } finally {
        try { pushed.close(options: options) } finally { mailbox.close(options: options) }
    }
}

private func checkDrain(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    let active = h2.openRequest("POST", "http", authority, "/draining", options: options)
    let cancelled = h2.openRequest("POST", "http", authority, "/cancelled", options: options)
    h2.shutdown(options: options)
    h2.shutdown(options: options)
    let sealed = try { h2.openRequest("GET", "http", authority, "/must-not-open", options: options); false }
        catch (error: IllegalStateException) { error.message.contains("draining") }
    if (!sealed) { throw IllegalStateException("local GOAWAY did not stop admission") }
    cancelled.close(options: options)
    if (active.output().write(ByteView("after-goaway"), options: options) != 12) {
        throw IllegalStateException("local GOAWAY interrupted an admitted stream")
    }
    active.endLocalStream(options: options)
    requireBody(active, 200, [0u8, 255u8, 42u8], options)
    active.close(options: options)
}

private func checkPeerDrain(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    let kept = h2.openRequest("POST", "http", authority, "/processed", options: options)
    let rejected = h2.openRequest("GET", "http", authority, "/excluded", endStreamOnHeaders: true, options: options)
    let excluded = try { rejected.awaitResponse(options: options); false } catch (_: IOException) { true }
    let evidence = rejected.goAwayEvidence.getOrThrow()
    let retained = kept.goAwayEvidence.getOrThrow()
    if (!excluded || !evidence.definitelyNotProcessed || evidence.lastStreamId.value != kept.id.value ||
        retained.definitelyNotProcessed) { throw IllegalStateException("wrong peer GOAWAY evidence") }
    let sealed = try { h2.openRequest("GET", "http", authority, "/must-not-replay", options: options); false }
        catch (error: IllegalStateException) { error.message.contains("draining") }
    if (!sealed || kept.output().write(ByteView("after-peer-goaway"), options: options) != 17) {
        throw IllegalStateException("peer GOAWAY did not preserve the admitted stream")
    }
    kept.endLocalStream(options: options)
    requireBody(kept, 200, [0u8, 255u8, 42u8], options)
    kept.close(options: options)
    rejected.close(options: options)
}

private func checkPool(net: LinuxNetworkEngine, port: UInt16, options: IOOptions): Unit {
    let pool = Http2Client(HttpRoute(HttpCleartextAssembly(net)), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    let origin = "http://127.0.0.1:${port}"
    try {
        let first = pool.openRequest(origin + "/one", "POST", options: options)
        let second = pool.openRequest(origin + "/two", "POST", options: options)
        let saturated = pool.observationSnapshot()
        if (saturated.reusable != 1 || saturated.streamLeases != 2 || saturated.availableStreams != 0) {
            throw IllegalStateException("pool confused physical and logical capacity")
        }
        let refused = try { pool.openRequest(origin + "/must-not-open", "GET", options: options); false }
            catch (error: IOException) { error.kind == IOErrorKind.Busy }
        if (!refused) { throw IllegalStateException("pool admitted a third concurrent stream") }
        for ((stream, expected) in [(first, 1u8), (second, 2u8)]) {
            if (stream.output().write(ByteView([expected]), options: options) != 1) {
                throw IllegalStateException("pool lost an admitted stream")
            }
            stream.endLocalStream(options: options)
        }
        requireBody(first, 200, [1u8], options)
        requireBody(second, 201, [2u8], options)
        if (pool.observationSnapshot().streamLeases != 2) { throw IllegalStateException("END_STREAM returned a live view") }
        first.close(options: options)
        second.close(options: options)
        if (pool.observationSnapshot().streamLeases != 0) { throw IllegalStateException("stream leases did not retire") }
        let replacement = pool.openRequest("http://127.0.0.2:${port}/replacement", "GET",
            endStreamOnHeaders: true, options: options)
        requireBody(replacement, 202, [3u8], options)
        replacement.close(options: options)
    } finally { pool.close(options: options) }
    if (!pool.isClosed()) { throw IllegalStateException("physical pool owner still live") }
}

private func checkPoolCloseFault(net: LinuxNetworkEngine, port: UInt16, options: IOOptions): Unit {
    let pool = Http2Client(HttpRoute(HttpCleartextAssembly(net)), policy: Http2PoolPolicy(maximumConnections: 1,
        maximumConnectionsPerOrigin: 1, maximumWaiters: 0))
    let next = "http://127.0.0.2:${port}"
    try {
        let first = pool.openRequest("http://127.0.0.1:${port}/first", "GET", endStreamOnHeaders: true, options: options)
        try { requireBody(first, 200, [1u8], options) } finally { first.close(options: options) }
        try {
            pool.openRequest(next + "/must-not-open", "GET", endStreamOnHeaders: true, options: options)
            throw IllegalStateException("A close diagnostic must fail the request that would replace the predecessor")
        } catch (error: IOException) {
            if (error.nativeStatus != 5 || error.transferred != 0) { throw error }
        }
        let retired = pool.observationSnapshot()
        if (retired.quarantined != 0 || retired.reusable != 0 || retired.draining != 0) {
            throw IllegalStateException("The diagnostic retained a proven predecessor")
        }
        getStdOut().write("RETIRED EIO(5,0)\n".toArray())
        let permit = Array<Byte>(1, repeat: 0)
        if (getStdIn().read(permit) != 1 || permit[0] != b'1') { throw IllegalStateException("missing peer permit") }
        let second = pool.openRequest(next + "/second", "GET", endStreamOnHeaders: true, options: options)
        try { requireBody(second, 202, [2u8], options) } finally { second.close(options: options) }
    } finally { pool.close(options: options) }
    if (!pool.isClosed()) { throw IllegalStateException("the successor still owns its endpoint") }
}

private func checkHealth(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    let probe = h2.pollHealth(options: options).getOrThrow().probe.getOrThrow()
    match (probe.wait(options: options)) {
        case Http2WriteState.Written => ()
        case _ => throw IllegalStateException("health probe did not reach the TCP peer")
    }
    let stream = h2.openRequest("GET", "http", authority, "/after-ping",
        endStreamOnHeaders: true, options: options)
    try { requireBody(stream, 200, [49u8], options) }
    finally { stream.close(options: options) }
}

private func checkWindow(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    if (h2.peerSettings.initialWindowSize != 1u32) { throw IllegalStateException("missing peer window") }
    let first = h2.openRequest("POST", "http", authority, "/slow", options: options)
    let out = first.output()
    if (out.write(ByteView("A"), options: options) != 1) { throw IllegalStateException("missing first byte") }
    let upload = spawnScoped {
        if (out.write(ByteView("BCD"), options: options) != 2 || out.write(ByteView("D"), options: options) != 1) {
            throw IllegalStateException("window grants not reflected in body progress")
        }
        first.endLocalStream(options: options)
    }
    let sibling = h2.openRequest("POST", "http", authority, "/sibling", options: options)
    if (sibling.output().write(ByteView("S"), options: options) != 1) { throw IllegalStateException("sibling stalled") }
    sibling.endLocalStream(options: options)
    requireBody(sibling, 200, [0xfau8], options)
    upload.await()
    requireBody(first, 204, [], options)
}

private func checkMultiplexed(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    let first = h2.openRequest("GET", "http", authority, "/first", endStreamOnHeaders: true, options: options)
    let reset = h2.openRequest("GET", "http", authority, "/reset", endStreamOnHeaders: true, options: options)
    let last = h2.openRequest("GET", "http", authority, "/last", endStreamOnHeaders: true, options: options)
    let firstReader = spawnScoped { requireBody(first, 200, [0u8, 0x81u8, 1u8, 0xfeu8], options) }
    let lastReader = spawnScoped { requireBody(last, 201, [0xffu8, 0u8, 13u8, 10u8], options) }
    try {
        let _ = reset.reader().read(Array<Byte>(1, repeat: 0), options: options)
        throw IllegalStateException("RST_STREAM appeared as normal EOF")
    } catch (error: IOException) {
        if (error.kind != IOErrorKind.BrokenPipe || error.transferred != 0) { throw error }
    }
    // The peer withholds both earlier END_STREAMs until it sees
    // this new request on the connection that delivered the RST.
    let after = h2.openRequest("GET", "http", authority, "/after-reset", endStreamOnHeaders: true, options: options)
    requireBody(after, 202, [0xfdu8, 7u8], options)
    firstReader.await()
    lastReader.await()
}

private func checkRollback(h2: Http2Connection, authority: String, options: IOOptions): Unit {
    if (h2.peerSettings.maxConcurrentStreams != 1u32) { throw IllegalStateException("peer limit not applied") }
    let rejected = try {
        let _ = h2.openRequest("GET", "http", authority, "/never", regular: Array<(String, String)>(128,
            repeat: ("x-field", "bounded")), options: options)
        false
    } catch (error: Exception) {
        if (!error.message.contains("header count")) { throw error }
        true
    }
    if (!rejected) { throw IllegalStateException("oversized header list published") }
    let valid = h2.openRequest("GET", "http", authority, "/accepted", endStreamOnHeaders: true, options: options)
    let a = Array<Byte>(1, repeat: 0u8)
    if (valid.awaitResponse(options: options).status != 200 ||
        valid.reader().read(a, options: options) != 1 || a[0] != 0xabu8) {
        throw IllegalStateException("first response prefix missing")
    }
    // Keep an unread byte of stream 3 while the one permitted slot opens 5.
    let early = h2.openRequest("GET", "http", authority, "/unread", endStreamOnHeaders: true, options: options)
    if (early.awaitResponse(options: options).status != 200 ||
        early.reader().read(a, options: options) != 1 || a[0] != 65u8) {
        throw IllegalStateException("missing prefix before early close")
    }
    early.close(options: options); early.abort()
    if (!early.isClosed() || early.bufferedBytes != 0) { throw IllegalStateException("early close retained bytes") }
    let after = h2.openRequest("GET", "http", authority, "/after-close", endStreamOnHeaders: true, options: options)
    requireBody(after, 202, [0xefu8], options)
    if (valid.reader().read(a, options: options) != 1 || a[0] != 0xcdu8 ||
        valid.reader().read(a, options: options) != 0) { throw IllegalStateException("detached suffix lost") }
    valid.close(); valid.close()
}

private enum H2FixtureServerMode { | Messages | Tunnels | WebSocket | Push | Seal | SealBeforeStart }

private func h2FixtureServerMode(argument: String): ?H2FixtureServerMode {
    match (argument) {
        case "server" => Some(H2FixtureServerMode.Messages)
        case "connect-server" => Some(H2FixtureServerMode.Tunnels)
        case "websocket-server" => Some(H2FixtureServerMode.WebSocket)
        case "push-server" => Some(H2FixtureServerMode.Push)
        case "seal-server" => Some(H2FixtureServerMode.Seal)
        case "sealed-server" => Some(H2FixtureServerMode.SealBeforeStart)
        case _ => None<H2FixtureServerMode>
    }
}

private func serveRequests(mode: H2FixtureServerMode): Unit {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            try {
                getStdOut().write("${listener.localAddress.port}\n".toArray())
                let options = IOOptions(deadline: Some(net.clock.now() + 8 * Duration.second))
                let peer = listener.accept(options: options)
                let h2 = Http2Connection.server(HttpDuplex.of(peer.views.direct),
                    configuration: Http2ServerConfiguration(
                        allowExtendedConnect: match (mode) {
                            case H2FixtureServerMode.Tunnels | H2FixtureServerMode.WebSocket => true
                            case _ => false
                        },
                        allowPush: if (let H2FixtureServerMode.Push <- mode) { true } else { false }))
                try {
                    if (let H2FixtureServerMode.SealBeforeStart <- mode) { h2.shutdown(options: options) }
                    h2.start(options: options)
                    match (mode) {
                        case H2FixtureServerMode.Messages => serveH2Messages(h2, options)
                        case H2FixtureServerMode.Tunnels => serveH2Tunnels(h2, options)
                        case H2FixtureServerMode.WebSocket => serveH2WebSocket(h2, options)
                        case H2FixtureServerMode.Push => serveH2Push(h2, options)
                        case H2FixtureServerMode.Seal => serveH2Sealed(h2, options)
                        case H2FixtureServerMode.SealBeforeStart =>
                            // A second TCP accept is the peer's proof that
                            // the first socket acknowledged its trailing PING.
                            listener.accept(options: options).views.direct.abort()
                            verifyH2Sealed(h2, options)
                    }
                    h2.shutdown(options: options)
                } catch (error: Exception) { h2.abort(); throw error }
                  catch (error: Error) { h2.abort(); throw error }
                finally { h2.finish(options: options) }
            } finally { listener.close() }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
}

private func verifyH2Sealed(h2: Http2Connection, options: IOOptions): Unit {
    try {
        let _ = h2.acceptRequest(options: options)
        throw IllegalStateException("sealed server accepted another request")
    } catch (error: IOException) {
        if (error.kind != IOErrorKind.Closed) { throw error }
    }
}

private func serveH2Sealed(h2: Http2Connection, options: IOOptions): Unit {
    let first = h2.acceptRequest(options: options)
    if (first.awaitRequest().path != "/held") { throw IllegalStateException("wrong request at drain boundary") }
    let initial = Array<Byte>(1, repeat: 0)
    readExactDirect(first.reader(), initial, options: options)
    if (initial[0] != b'!') { throw IllegalStateException("unexpected first DATA byte") }
    h2.shutdown(options: options)
    let body = Array<Byte>(4, repeat: 0)
    let reader = first.reader()
    readExactDirect(reader, body, options: options)
    if (body != "kept".toArray() || reader.read(Array<Byte>(1, repeat: 0), options: options) != 0) {
        throw IllegalStateException("HTTP/2 sealed server did not finish the admitted upload")
    }
    h2.sendResponseHead(first, 204, endStreamOnHeaders: true, options: options)
    let pending = h2.acceptRequest(options: options)
    if (pending.awaitRequest().path != "/pending") { throw IllegalStateException("pending request was not retained") }
    h2.sendResponseHead(pending, 202, endStreamOnHeaders: true, options: options)
    verifyH2Sealed(h2, options)
}

private func serveH2Messages(h2: Http2Connection, options: IOOptions): Unit {
    let first = h2.acceptRequest(options: options)
    let second = h2.acceptRequest(options: options)
    if (first.awaitRequest().path != "/reset" || second.awaitRequest().path != "/binary") {
        throw IllegalStateException("server accepted a request twice or out of order")
    }
    if (first.reader().read(Array<Byte>(1, repeat: 0), options: options) != 0 ||
        first.trailers.getOrThrow().first("x-final") != Some("complete")) {
        throw IllegalStateException("request trailers not delivered as terminal metadata")
    }
    h2.sendInformational(second, 103, options: options)
    h2.sendResponseHead(second, 200, regular: [("x-order", "second")], options: options)
    if (second.output().write(ByteView([0u8, 254u8]), options: options) != 2) {
        throw IllegalStateException("incorrect server DATA count")
    }
    second.endLocalStream(options: options)
    h2.resetStream(first)
    let third = h2.acceptRequest(options: options)
    if (third.awaitRequest().path != "/after") { throw IllegalStateException("bad third request") }
    h2.sendResponseHead(third, 204, endStreamOnHeaders: true, options: options)
}

private func serveH2Push(h2: Http2Connection, options: IOOptions): Unit {
    let parent = h2.acceptRequest(options: options)
    let request = parent.awaitRequest(options: options)
    let target = "http://${request.authority}/pushed"
    if (request.path == "/disabled") {
        let refused = try { let _ = pushHttp2(h2, parent, target, options: options); false }
            catch (_: IllegalStateException) { true }
        if (!refused) { throw IllegalStateException("peer disablement was ignored") }
        h2.sendResponseHead(parent, 204, endStreamOnHeaders: true, options: options)
        return
    }
    let pushed = pushHttp2(h2, parent, target, fields: [("x-push", "1")], options: options)
    h2.sendResponseHead(parent, 200, options: options)
    writeAllDirect(parent.output(), ByteView("parent"), options: options)
    parent.endLocalStream(options: options)
    parent.close(options: options)
    let sibling = h2.acceptRequest(options: options)
    if (sibling.awaitRequest(options: options).path != "/sibling") { throw IllegalStateException("unexpected sibling") }
    h2.sendResponseHead(sibling, 204, endStreamOnHeaders: true, options: options)
    try {
        pushed.sendHead(200, fields: [("content-length", "2")], options: options)
        writeAllDirect(pushed.output(), ByteView([0xffu8, 0x00u8]), options: options)
        pushed.finish(options: options)
    } finally { pushed.close(options: options) }
}

private func serveH2WebSocket(h2: Http2Connection, options: IOOptions): Unit {
    let invalid = h2.acceptRequest(options: options)
    let rejected = try { let _ = acceptWebSocket(h2, invalid, options: options); false }
        catch (_: IllegalArgumentException) { true }
    if (!rejected) { throw IllegalStateException("invalid WebSocket request established") }
    h2.sendResponseHead(invalid, 400, endStreamOnHeaders: true, options: options)
    let end = invalid.reader().read(Array<Byte>(1, repeat: 0), options: options)
    if (end != 0) { throw IllegalStateException("refused request has unexpected bytes") }
    invalid.close(options: options)
    let tunnel = h2.acceptRequest(options: options)
    let session = acceptWebSocket(h2, tunnel, subProtocol: Some("chat"), options: options)
    let ping = session.receive(options: options)
    if (ping.opcode != WebSocketOpcode.Ping || ping.payload != [b'x']) { throw IllegalStateException("wrong PING") }
    let message = session.receive(options: options)
    if (message.opcode != WebSocketOpcode.Binary || message.payload != [0x00u8, 0xffu8]) {
        throw IllegalStateException("wrong masked binary payload")
    }
    session.send(WebSocketFrame(WebSocketOpcode.Binary, payload: [0xffu8, 0x00u8]), options: options)
    let sibling = h2.acceptRequest(options: options)
    if (sibling.awaitRequest(options: options).path != "/sibling") { throw IllegalStateException("wrong sibling") }
    h2.sendResponseHead(sibling, 200, regular: [("content-length", "2")], options: options)
    writeAllDirect(sibling.output(), ByteView("ok"), options: options)
    sibling.endLocalStream(options: options)
    sibling.close(options: options)
    let close = session.receive(options: options)
    if (close.opcode != WebSocketOpcode.Close || !session.isClosed() ||
        !tunnel.isPeerEnded || !tunnel.isLocallyEnded || tunnel.endpoint.isSome()) {
        throw IllegalStateException("WebSocket close did not retire both HTTP/2 directions")
    }
}

private func checkH2Tunnels(net: LinuxNetworkEngine, authority: String, options: IOOptions): Unit {
    let route = "http://${authority}"
    let pool = Http2Client(HttpRoute(HttpCleartextAssembly(net)),
        policy: Http2PoolPolicy(maximumConnections: 1, maximumConnectionsPerOrigin: 1))
    try {
        let first = connectedTunnel(pool.connect(route, Http2ConnectTarget.Authority("[::1]:8080"), options: options))
        let stop = CancellationSource()
        let second = connectedTunnel(pool.connect(route, Http2ConnectTarget.Extended("${route}/protocol", "example"),
            options: IOOptions(token: stop.token, deadline: options.deadline)))
        stop.cancel()
        let sibling = pool.openRequest("${route}/sibling", "GET", endStreamOnHeaders: true, options: options)
        writeAllDirect(first.output(), ByteView([0u8, 255u8]), options: options)
        writeAllDirect(second.output(), ByteView([2u8, 128u8]), options: options)
        first.endLocalStream(options: options)
        second.endLocalStream(options: options)
        requireBody(sibling, 200, [42u8], options)
        requireBody(first, 200, [255u8, 0u8], options)
        requireBody(second, 204, [128u8, 2u8], options)
        for (stream in [first, second, sibling]) { stream.close(options: options) }
        match (pool.connect(route, Http2ConnectTarget.Authority("rejected.example.test:443"),
            regular: [("Proxy-Authorization", "Basic explicit-hop")], options: options)) {
            case Http2ConnectResult.Rejected(response) =>
                requireBody(response, 407, [78u8, 111u8], options)
                if (response.trailers.getOrThrow().first("x-final") != Some("done")) {
                    throw IllegalStateException("CONNECT refusal lost trailers")
                }
                response.close(options: options)
            case _ => throw IllegalStateException("407 incorrectly opened a tunnel")
        }
        pool.retire(options: options)
    } finally { pool.close() }
}

private func connectedTunnel(result: Http2ConnectResult): Http2Stream {
    match (result) {
        case Http2ConnectResult.Connected(stream) => stream
        case Http2ConnectResult.Rejected(stream) =>
            stream.abort()
            throw IllegalStateException("the expected tunnel was refused")
    }
}

private func serveH2Tunnels(h2: Http2Connection, options: IOOptions): Unit {
    let first = h2.acceptRequest(options: options)
    let second = h2.acceptRequest(options: options)
    let sibling = h2.acceptRequest(options: options)
    let ordinary = first.awaitRequest(options: options)
    let extended = second.awaitRequest(options: options)
    if (ordinary.method != "CONNECT" || ordinary.authority != "[::1]:8443" ||
        ordinary.protocol.isSome() || extended.protocol != Some("example") || extended.path != "/tunnel" ||
        sibling.awaitRequest(options: options).path != "/sibling") {
        throw IllegalStateException("the server admitted wrong CONNECT metadata")
    }
    h2.sendResponseHead(sibling, 204, endStreamOnHeaders: true, options: options)
    for (stream in [first, second]) {
        h2.sendResponseHead(stream, 200, options: options)
        let input = stream.reader()
        let payload = Array<Byte>(2, repeat: 0)
        readExactDirect(input, payload, options: options)
        if (input.read(Array<Byte>(1, repeat: 0), options: options) != 0) {
            throw IllegalStateException("CONNECT half-close did not terminate peer input")
        }
        writeAllDirect(stream.output(), ByteView([payload[1], payload[0]]), options: options)
        stream.endLocalStream(options: options)
        stream.close(options: options)
    }
    sibling.close(options: options)
}
