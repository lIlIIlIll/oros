/*
 * Real plaintext HTTP/1.1 client and server over the selected Linux network
 * provider (WS-04).
 *
 * Nothing here is a stand-in transport: the client dials loopback with
 * `LinuxNetworkEngine`, the server accepts the same kernel connections through
 * `LinuxTcpListener`, and every message is parsed and framed by `oros.http`.
 * The client and the server run in independent task scopes, so one connection
 * is never handed to a second party inside one scope.
 *
 * External invocation contract (the process helper passes tokens after the
 * executable, so `args` never contains the program name):
 *
 *   main                                     self-qualification, prints PASS http-loopback
 *   main --url <http-url>                    client only: decoded body on stdout, status on stderr
 *   main --listen <ip:port> [--requests N]   server only: serves until stopped, prints PASS http-serve ...
 *
 * Both external modes bound every operation with a finite deadline, so an
 * absent peer fails instead of hanging. They exist so this binary can be driven
 * against a foreign HTTP/1.1 peer in either direction, with no test-only path.
 */

package oros_http_loopback_example

import oros.bytes.{ByteBuffer, ByteView, compare}
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.http.{
    HttpClient, HttpCleartextAssembly, HttpDuplex, Http1ClientRequest, Http1MessageBody,
    Http1Release, Http1ServerConnection, Http1ServerResponse, HttpLimits,
    Http1ChunkException, Http1FramingException, Http1ParseException,
    HttpAssemblyErrorCode, HttpAssemblyException, HttpBodyOwnership, HttpHeaders, HttpHeadersBuilder, HttpMethod,
    HttpOrigin, Http1ConnectionOwnership, Http1ServerRequest, HttpRoute, HttpRouteSelection
}
import oros.io.{DirectBytesReader, DirectReader, IOErrorKind, IOException, IOOptions}
import oros.net.{TcpConnection, TcpDialer, TcpListener}
import oros.time.{Clock, ClockDomain, MonotonicInstant}
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import std.core.Duration
import std.env.getStdOut
import std.net.IPSocketAddress
import std.sync.AtomicInt64
import std.time.MonoTime

/* One finite bound for every acquisition and message in this example. */
let ExchangeBudget = Duration.second * 30

let fixedBody = "ABCDE"
let chunkedRequestBody = "request-chunk"
let chunkedResponseBody = "response-chunk"
/* A body long enough that reading four bytes is unambiguously a partial read. */
let largeBody = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz"
/* Shorter than the length the server declares, to make a real EOF truncation. */
let truncatedBody = "short"

/*
 * Counts real acquisitions, parsed requests, and deliberately truncated responses.
 */
class Counters {
    let connects = AtomicInt64(0)
    let accepts = AtomicInt64(0)
    let requests = AtomicInt64(0)
    let truncated = AtomicInt64(0)
}

/*
 * The cleartext assembly's dialer, wrapped only to count dials. A refused
 * scheme must not reach it at all, which is what makes the HTTPS case a claim
 * about ordering rather than about an error string.
 */
class CountingDialer <: TcpDialer {
    private let inner: TcpDialer
    private let counters: Counters

    init(inner: TcpDialer, counters: Counters) {
        this.inner = inner
        this.counters = counters
    }

    public prop clock: Clock {
        get() { inner.clock }
    }

    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        counters.connects.fetchAdd(1)
        inner.connect(peer, options: options)
    }
}

func boundedOptions(clock: Clock, budget!: Duration = ExchangeBudget): IOOptions {
    IOOptions(deadline: Some(clock.now() + budget))
}

func requireFixture(what: String, condition: Bool): Unit {
    if (!condition) { throw IllegalStateException(what) }
}

func isReusableRelease(release: Http1Release): Bool {
    match (release) {
        case Http1Release.Reusable => true
        case Http1Release.Discarded => false
    }
}

func readAll(reader: DirectReader, options: IOOptions, limit!: Int64 = 65536): Array<Byte> {
    let buffer = Array<Byte>(4096, repeat: 0)
    let out = ByteBuffer()
    while (true) {
        let count = reader.read(buffer, options: options)
        if (count < 0 || count > buffer.size) { throw IllegalStateException("reader returned an invalid count") }
        if (count == 0) { break }
        if (count > limit - out.length) { throw IllegalStateException("body exceeded the fixture limit") }
        out.append(ByteView(buffer).slice(0, count))
    }
    out.toArray()
}

/*
 * A refused message must report its own exact class with no payload progress,
 * not merely "some IOException".
 */
func expectRefused(what: String, kind: IOErrorKind, action: () -> Unit): Unit {
    var matched = false
    try {
        action()
    } catch (error: IOException) {
        matched = error.kind == kind && error.transferred == 0
    }
    requireFixture("${what}: not ${kind}(0)", matched)
}

/* ---- server side ---- */


/*
 * Answers one request. Returns false when the connection must stop. A response
 * body shorter than its declared length is the server's own truncation: it
 * fails the response, so the caller sees the connection end.
 */
func answerOne(connection: Http1ServerConnection, request: Http1ServerRequest, clock: Clock): Bool {
    let options = boundedOptions(clock)
    if (request.head.target == "/seal") { connection.sealRequests() }
    if (request.head.method.value == "POST" && request.head.target == "/echo") {
        /* A chunked request body is read to its real end before answering. */
        let body = readAll(request.body, options)
        if (compare(ByteView(body), ByteView(chunkedRequestBody)) != EQ) {
            return isReusableRelease(connection.sendResponse(Http1ServerResponse(400, reason: "Bad Request",
                body: Some(Http1MessageBody.bytes(ByteView.empty))), options: options))
        }
        return isReusableRelease(connection.sendResponse(
            Http1ServerResponse(200, reason: "OK",
                headers: HttpHeadersBuilder().add("X-Echo", "chunked").build(),
                body: Some(Http1MessageBody(None, { => DirectBytesReader(ByteView(chunkedResponseBody)) },
                    ownership: HttpBodyOwnership.Replayable))),
            options: options))
    }
    if (request.head.target == "/truncate") {
        /* The declared length is larger than the bytes the body can supply. */
        return isReusableRelease(connection.sendResponse(
            Http1ServerResponse(200, reason: "OK",
                body: Some(Http1MessageBody(Some(Int64(largeBody.size)),
                    { => DirectBytesReader(ByteView(truncatedBody)) }))),
            options: options))
    }
    if (request.head.target == "/large") {
        return isReusableRelease(connection.sendResponse(
            Http1ServerResponse(200, reason: "OK",
                body: Some(Http1MessageBody.bytes(ByteView(largeBody)))),
            options: options))
    }
    isReusableRelease(connection.sendResponse(
        Http1ServerResponse(200, reason: "OK", body: Some(Http1MessageBody.bytes(ByteView(fixedBody)))),
        options: options))
}

func serveConnection(duplex: HttpDuplex, counters: Counters, clock: Clock, requests!: Int64 = 0): Unit {
    let connection = Http1ServerConnection(duplex, ownership: Http1ConnectionOwnership.Owned,
        limits: HttpLimits(maxBodyBytes: 65536), readSize: 4096)
    try {
        while (requests == 0 || counters.requests.load() < requests) {
            let next = connection.nextRequest(options: boundedOptions(clock))
            match (next) {
                case None => return
                case Some(request) =>
                    let keep = try {
                        answerOne(connection, request, clock)
                    } catch (error: IOException) {
                        if (request.head.target == "/truncate" && error.kind == IOErrorKind.UnexpectedEof &&
                            error.transferred == Int64(truncatedBody.size)) {
                            counters.truncated.fetchAdd(1)
                            counters.requests.fetchAdd(1)
                            return
                        }
                        throw error
                    }
                    counters.requests.fetchAdd(1)
                    if (!keep) { return }
            }
        }
    } catch (_: Http1ParseException) {
        return
    } catch (_: Http1FramingException) {
        return
    } catch (_: Http1ChunkException) {
        return
    } catch (error: IOException) {
        // A bad or disconnected peer ends its own connection, not the listener.
        if (error.kind != IOErrorKind.UnexpectedEof && error.kind != IOErrorKind.TimedOut &&
            !(error.kind == IOErrorKind.Other && (error.nativeStatus == 104 || error.nativeStatus == 32))) {
            throw error
        }
    } finally {
        connection.close(options: boundedOptions(clock))
    }
}

/*
 * Accepts until the listener is closed by the owning scope. A closed listener
 * stops acquisition, so this loop cannot wait forever on a finished client.
 */
func serveLoop(listener: TcpListener, counters: Counters, clock: Clock): Unit {
    while (true) {
        let incoming = try {
            listener.accept(options: boundedOptions(clock))
        } catch (error: IOException) {
            if (error.kind == IOErrorKind.Closed) { return }
            throw error
        }
        counters.accepts.fetchAdd(1)
        let duplex = HttpDuplex(
            incoming.views.direct.reader.getOrThrow(),
            incoming.views.direct.writer.getOrThrow(),
            incoming.views.direct
        )
        serveConnection(duplex, counters, clock)
    }
}

/* ---- client side ---- */

func clientRequest(method: String, headers!: HttpHeaders = HttpHeaders(),
    body!: Option<Http1MessageBody> = None): Http1ClientRequest {
    Http1ClientRequest(HttpMethod(method), headers: headers, body: body)
}

func openBody(length: Option<Int64>, text: String): Http1MessageBody {
    Http1MessageBody(length, { => DirectBytesReader(ByteView(text)) },
        ownership: HttpBodyOwnership.Replayable)
}

/*
 * The whole client scenario. Every assertion is a byte prefix, a framing
 * decision or a dial/accept/request count; deadlines only bound the failure of
 * an absent peer and never decide who won.
 */
func runClient(route: HttpRoute, counters: Counters, clock: Clock, port: UInt16): Unit {
    let client = HttpClient(route, readSize: 4096)
    try { verifyExchanges(client, route, counters, clock, port) }
    finally { client.close(options: boundedOptions(clock)) }
}

func verifyExchanges(client: HttpClient, route: HttpRoute, counters: Counters, clock: Clock, port: UInt16): Unit {
    let base = "http://127.0.0.1:${port}"
    let budget = boundedOptions(clock)

    /* 1. Fixed-length response on the first accepted connection. */
    let first = client.request("${base}/fixed", clientRequest("GET"), options: budget)
    let firstBytes = readAll(first.body, budget)
    requireFixture("first status", first.head.status == 200)
    requireFixture("first body prefix", String.fromUtf8(firstBytes) == fixedBody)
    requireFixture("first payload progress", first.body.bodyBytesRead == Int64(fixedBody.size))
    requireFixture("first release", isReusableRelease(first.release(options: boundedOptions(clock))))
    requireFixture("first dial count", counters.connects.load() == 1)
    requireFixture("first accept count", counters.accepts.load() == 1)

    /* 3. Chunked request and chunked response on that very connection. */
    let second = client.request(
        "${base}/echo",
        clientRequest("POST", headers: HttpHeadersBuilder().add("X-Request", "chunked").build(),
            body: Some(openBody(None, chunkedRequestBody))),
        options: budget
    )
    let secondBytes = readAll(second.body, budget)
    requireFixture("chunked status", second.head.status == 200)
    requireFixture("chunked response prefix", String.fromUtf8(secondBytes) == chunkedResponseBody)
    requireFixture("chunked payload progress", second.body.bodyBytesRead == Int64(chunkedResponseBody.size))
    requireFixture("echo header kept", second.head.headers.getFirst("x-echo") == Some("chunked"))
    requireFixture("chunked release", isReusableRelease(second.release(options: boundedOptions(clock))))
    requireFixture("both messages reused one connection", counters.connects.load() == 1 &&
        counters.accepts.load() == 1)

    /* 4. Unread-body discard: four bytes of a declared body, then release. Not a transfer error. */
    let third = client.request("${base}/large",
        clientRequest("GET"), options: budget)
    let prefix = Array<Byte>(4, repeat: 0)
    var prefixCount: Int64 = 0
    while (prefixCount < prefix.size) {
        let n = third.body.read(prefix[prefixCount..], options: budget)
        requireFixture("discarded body ended early", n > 0)
        prefixCount += n
    }
    requireFixture("wrong discarded prefix", String.fromUtf8(prefix) == largeBody[0..4])
    requireFixture("discarded body is incomplete", !third.body.isComplete)
    requireFixture("discarded body is not reusable", !third.isReusable)
    requireFixture("discarded release", !isReusableRelease(third.release(options: boundedOptions(clock))))
    requireFixture("discard consumed no extra connection", counters.connects.load() == 1 &&
        counters.accepts.load() == 1)

    /* 5. The next exchange must use a newly accepted connection. */
    let fourth = client.request("${base}/fixed", clientRequest("GET"), options: budget)
    let fourthBytes = readAll(fourth.body, budget)
    requireFixture("post-discard body", String.fromUtf8(fourthBytes) == fixedBody)
    requireFixture("post-discard release", isReusableRelease(fourth.release(options: boundedOptions(clock))))
    requireFixture("post-discard redial", counters.connects.load() == 2)
    requireFixture("post-discard accept", counters.accepts.load() == 2)

    /*
     * 6. Pure EOF truncation: the server declares more than it sends, so the
     * next message arrives as a real EOF inside the body rather than as a stop.
     */
    let fifth = client.request("${base}/truncate",
        clientRequest("GET"), options: budget)
    let torn = Array<Byte>(Int64(truncatedBody.size) + 1, repeat: 0)
    var tornPrefix: Int64 = 0
    var tornCode = false
    try {
        while (true) {
            let count = fifth.body.read(torn[tornPrefix..], options: budget)
            if (count == 0) { break }
            tornPrefix += count
            requireFixture("received bytes beyond the truncated source", tornPrefix < torn.size)
        }
    } catch (error: IOException) {
        tornCode = error.kind == IOErrorKind.UnexpectedEof && error.transferred == 0
    }
    requireFixture("truncated response was not detected", tornCode)
    requireFixture("truncation prefix", tornPrefix == Int64(truncatedBody.size) &&
        String.fromUtf8(torn.slice(0, tornPrefix)) == truncatedBody)
    requireFixture("truncated body reports progress", fifth.body.bodyBytesRead == Int64(truncatedBody.size))
    requireFixture("truncated body is incomplete", !fifth.body.isComplete)
    requireFixture("truncated body is not reusable", !fifth.isReusable)
    requireFixture("truncated release", !isReusableRelease(fifth.release(options: boundedOptions(clock))))

    /*
     * 8. Stop classes. These run last so the assertions above describe only
     * the five real messages, and each refusal reports its own class with zero
     * payload progress rather than an arbitrary I/O failure.
     */
    let cancelled = CancellationSource()
    cancelled.cancel()
    expectRefused("cancelled request", IOErrorKind.Cancelled, { =>
        let _ = client.request("${base}/fixed", clientRequest("GET"), options: IOOptions(token: cancelled.token))
    })
    let elapsed = clock.now() - Duration.second
    expectRefused("elapsed deadline", IOErrorKind.TimedOut, { =>
        let _ = client.request("${base}/fixed", clientRequest("GET"), options: IOOptions(deadline: Some(elapsed)))
    })
    var foreignCode = false
    try {
        let alien = MonotonicInstant(MonoTime.now(), domain: ClockDomain())
        let _ = client.request("${base}/fixed", clientRequest("GET"), options: IOOptions(deadline: Some(alien)))
    } catch (_: IllegalArgumentException) {
        foreignCode = true
    }
    requireFixture("foreign clock domain reported as a timeout instead of an argument error", foreignCode)

    /* 9. https is refused, before any resolution or dial, on an isolated route. */
    let secureOrigin = HttpOrigin.parse("https://127.0.0.1:443/")
    let secureRefused = match (route.selection(secureOrigin)) {
        case HttpRouteSelection.Refused => true
        case _ => false
    }
    requireFixture("https was not refused by route selection", secureRefused)
    var secureCode = false
    try {
        let _ = route.assemble(secureOrigin, options: boundedOptions(clock))
    } catch (error: HttpAssemblyException) {
        secureCode = match (error.code) {
            case HttpAssemblyErrorCode.SecureRouteUnavailable => true
            case _ => false
        }
    }
    requireFixture("https did not report a missing secure route", secureCode)
}

main(args: Array<String>): Int64 {
    spawnScoped { run(args) }.await()
}

func run(args: Array<String>): Int64 {
    if (args.size == 0) { return selfTest() }
    if (args.size == 2 && args[0] == "--gzip-interop") { return externalClient(args[1], false, gzipPeer: true) }
    if (args.size == 3 && args[0] == "--sse-interop") { return qualifySse(args[1], args[2]) }
    if (args.size == 2 && args[0] == "--sse-serve-interop") { return qualifySseServer(args[1]) }
    if (args.size == 4 && args[0] == "--http1-pool-interop") { return qualifyHttpPool(args[1], args[2], args[3]) }
    if (args.size == 3 && args[0] == "--forward-proxy-interop") { return qualifyHttpProxy(args[1], args[2]) }
    if (args.size == 2 && args[0] == "--http1-connect-interop") { return qualifyHttpConnect(args[1]) }
    if (args.size == 2 && args[0] == "--http1-connect-pool") { return qualifyPooledHttpConnect(args[1]) }
    if (args.size == 3 && args[0] == "--http1-connect-pool") {
        return qualifyPooledHttpConnect(args[1], proxy: Some(args[2]))
    }
    if (args.size == 2 && args[0] == "--http1-upgrade-interop") { return qualifyHttpUpgrade(args[1]) }
    if (args.size == 2 && args[0] == "--http1-pooled-upgrade-interop") { return qualifyPooledHttpUpgrade(args[1]) }
    if (args.size == 3 && args[0] == "--http1-generation-interop") { return qualifyHttpGeneration(args[1], args[2]) }
    if (args.size == 4 && args[0] == "--http1-rotate-resolver") { return qualifyResolverRotation(args[1], args[2], args[3]) }
    if (args.size == 2 && args[0] == "--http1-resolver-retained") { return qualifyResolverRetention(args[1]) }
    if (args.size == 5 && args[0] == "--http1-resolver-security") {
        return qualifyDnsSecurity(args[1..4], args[4] == "proxy")
    }
    if (args.size == 2 && args[0] == "--http1-resolver-transferred") { return qualifyTransferredDnsSecurity(args[1]) }
    if (args.size == 4 && args[0] == "--http1-rotate-proxy-resolver") {
        return qualifyProxyResolverRotation(args[1], args[2], args[3])
    }
    if (args.size == 4 && args[0] == "--http1-retry") { return qualifyHttpRetry(args[1], args[2], args[3]) }
    if (args.size == 3 && args[0] == "--http1-retry-budget") { return qualifyRetryBudget(args[1], args[2]) }
    if (args.size == 2 && args[0] == "--http1-continue-interop") {
        let request = Http1ClientRequest(HttpMethod("POST"), 250 * Duration.millisecond,
            headers: HttpHeaders.builder().add("Expect", "100-continue").build(),
            body: Some(Http1MessageBody.bytes(ByteView("data"))))
        return externalClient(args[1], false, request: request)
    }
    var url: Option<String> = None
    var listenAddress: Option<String> = None
    var followRedirects = false
    var requests: Int64 = 0
    var index: Int64 = 0
    while (index < args.size) {
        let flag = args[index]
        if (flag == "--url" && index + 1 < args.size) {
            url = Some(args[index + 1])
            index += 2
        } else if (flag == "--follow-redirects") {
            followRedirects = true
            index++
        } else if (flag == "--listen" && index + 1 < args.size) {
            listenAddress = Some(args[index + 1])
            index += 2
        } else if (flag == "--requests" && index + 1 < args.size) {
            requests = parseCount(args[index + 1])
            index += 2
        } else {
            throw IllegalArgumentException("unknown or incomplete argument: ${flag}")
        }
    }
    match ((url, listenAddress)) {
        case (Some(target), None) => externalClient(target, followRedirects)
        case (None, Some(address)) where !followRedirects => externalServer(address, requests)
        case _ => throw IllegalArgumentException("use --url <http-url> [--follow-redirects] or --listen <ip:port> [--requests N]")
    }
}

func parseCount(text: String): Int64 {
    if (text.size == 0 || text.size > 9) { throw IllegalArgumentException("count must be a small decimal") }
    var value: Int64 = 0
    for (index in 0..text.size) {
        let byte = text[index]
        if (byte < 0x30 || byte > 0x39) { throw IllegalArgumentException("count must be a small decimal") }
        value = value * 10 + Int64(byte - 0x30)
    }
    value
}

/* Splits `ip:port` at its last colon so a bracketed IPv6 literal still works. */
func splitEndpoint(text: String): (String, Int64) {
    var colon: Int64 = -1
    for (index in 0..text.size) {
        if (text[index] == 0x3A) { colon = index }
    }
    if (colon <= 0 || colon == text.size - 1) { throw IllegalArgumentException("endpoint needs ip:port") }
    let host = text[0..colon]
    (if (host.startsWith("[") && host.endsWith("]")) { host[1..host.size - 1] } else { host },
        parseCount(text[colon + 1..text.size]))
}

/* ---- external invocation ---- */

func externalClient(url: String, followRedirects: Bool, gzipPeer!: Bool = false,
    request!: Http1ClientRequest = clientRequest("GET")): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let counters = Counters()
            let route = HttpRoute(HttpCleartextAssembly(CountingDialer(net, counters)))
            let client = HttpClient(route, readSize: 4096)
            let budget = boundedOptions(route.clock)
            try {
                if (gzipPeer) { qualifyGzip(client, url, budget, counters); return 0 }
                let response = if (followRedirects) { client.requestFollowingRedirects(url, request, options: budget) }
                    else { client.request(url, request, options: budget) }
                let body = readAll(response.body, budget)
                response.release(options: budget)
                getStdOut().write(body)
                eprintln("PASS http-client status=${response.head.status} bytes=${body.size}")
            } finally { client.close(options: boundedOptions(route.clock)) }
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    0
}

func externalServer(address: String, requests: Int64): Int64 {
    let (host, port) = splitEndpoint(address)
    if (port > 65535) { throw IllegalArgumentException("--listen port must be 0..65535") }
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let counters = Counters()
            let listener = net.listen(IPSocketAddress(host, UInt16(port)))
            let clock = net.clock
            try {
                eprintln("LISTEN port=${listener.localAddress.port}")
                while (true) {
                    let incoming = listener.accept(options: boundedOptions(clock))
                    counters.accepts.fetchAdd(1)
                    let duplex = HttpDuplex(
                        incoming.views.direct.reader.getOrThrow(),
                        incoming.views.direct.writer.getOrThrow(),
                        incoming.views.direct
                    )
                    serveConnection(duplex, counters, clock, requests: requests)
                    if (requests > 0 && counters.requests.load() >= requests) { break }
                }
            } finally {
                listener.close()
            }
            println("PASS http-serve requests=${counters.requests.load()} accepts=${counters.accepts.load()}")
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    0
}

/* ---- self qualification ---- */

func selfTest(): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let counters = Counters()
            let listener = net.listen(IPSocketAddress("127.0.0.1", 0))
            let port = listener.localAddress.port
            requireFixture("ephemeral port was not allocated", port != 0)
            let route = HttpRoute(HttpCleartextAssembly(CountingDialer(net, counters)))
            let clock = route.clock
            let server = spawnScoped { serveLoop(listener, counters, clock) }
            try {
                spawnScoped { runClient(route, counters, clock, port) }.await()
            } finally {
                /* Releasing a pending accept is what stops an idle server. */
                try { listener.close() } finally { server.await() }
            }
            /* Two kernel connections: one reused for three messages, one for two. */
            requireFixture("accept count", counters.accepts.load() == 2)
            requireFixture("dial count", counters.connects.load() == 2)
            requireFixture("request count", counters.requests.load() == 5)
            requireFixture("server did not detect the exact truncated response", counters.truncated.load() == 1)
            println("PASS http-loopback accepts=${counters.accepts.load()} dials=${counters.connects.load()} requests=${counters.requests.load()} truncated=${counters.truncated.load()}")
        } finally {
            net.shutdown()
        }
    } finally {
        streams.shutdown()
    }
    0
}
