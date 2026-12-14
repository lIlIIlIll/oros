package oros_http_loopback_example

import oros.bytes.ByteView
import oros.http.{Http1ClientRequest, Http1MessageBody, Http1Response, Http1TruncatedMessage, HttpBodyOwnership, HttpHeaders,
    HttpCleartextAssembly, HttpClient, HttpMethod, HttpRetryPolicy, HttpRetrySafety, HttpRoute}
import oros.io.{IOFailureReason, IOException, IOOptions}
import oros.net.{DnsClient, DnsClientConfig, DnsError, DnsResolveReason, NetworkErrorCode, NetworkIOException, Resolver}
import oros.time.{Clock, MonotonicInstant}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxDnsTransactionIds, LinuxNetworkEngine}
import std.convert.Parsable
import std.env.getStdOut
import std.net.IPSocketAddress

private class RetryPeerResolver <: Resolver {
    private let first: IPSocketAddress
    private let next: IPSocketAddress
    private let time: Clock
    private let deadline: ?MonotonicInstant
    var attempts = 0

    init(first: IPSocketAddress, next: IPSocketAddress, time: Clock, deadline: ?MonotonicInstant) {
        this.first = first
        this.next = next
        this.time = time
        this.deadline = deadline
    }

    public prop clock: Clock { get() { time } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        requireFixture("retry changed authority or restarted the deadline",
            host == "attempt.example.test" && port == 80u16 && options.deadline == deadline)
        attempts++
        [if (attempts == 1) { first } else { next }]
    }
}

private func retryRequest(mode: String): Http1ClientRequest {
    if (mode == "expect-reset" || mode == "expect-final") {
        return Http1ClientRequest(HttpMethod("PUT"), 5 * Duration.second,
            headers: HttpHeaders.builder().add("Expect", "100-continue").build(),
            body: Some(Http1MessageBody.bytes(ByteView("value"), ownership: HttpBodyOwnership.Replayable)))
    }
    let post = mode == "post" || mode == "explicit"
    let body = if (mode == "one-shot") {
        Some(Http1MessageBody(Some(5), { => throw IllegalStateException("one-shot opener ran without submission") }))
    } else if (post) { Some(Http1MessageBody.bytes(ByteView("value"), ownership: HttpBodyOwnership.Replayable)) }
    else { None<Http1MessageBody> }
    Http1ClientRequest(HttpMethod(if (post) { "POST" } else { "GET" }), body: body)
}

private func retryPolicy(mode: String): ?HttpRetryPolicy {
    match (mode) {
        case "disabled" => None<HttpRetryPolicy>
        case "limit" => Some(HttpRetryPolicy(maximumAttempts: 1))
        case "exhausted" => Some(HttpRetryPolicy(maximumAttempts: 3))
        case "explicit" => Some(HttpRetryPolicy(safety: HttpRetrySafety.ExplicitlySafe))
        case _ => Some(HttpRetryPolicy())
    }
}

private func runRetryPeer(net: LinuxNetworkEngine, deadPort: UInt16, livePort: UInt16, mode: String): Unit {
    let dead = IPSocketAddress("127.0.0.1", deadPort)
    let live = IPSocketAddress("127.0.0.1", livePort)
    let options = boundedOptions(net.clock, budget: 8 * Duration.second)
    let startsLive = mode.startsWith("delivered") || mode.startsWith("expect-")
    let resolver = RetryPeerResolver(if (startsLive) { live } else { dead },
        if (mode == "exhausted") { dead } else { live }, net.clock, options.deadline)
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver))))
    try {
        let attempt = { => client.request("http://attempt.example.test/retry", retryRequest(mode), options: options,
            retry: retryPolicy(mode)) }
        if (mode == "get" || mode == "explicit" || startsLive) {
            verifyRetryResponse(attempt(), mode, options)
            requireFixture("wrong number of original/transient attempts", resolver.attempts ==
                (if (mode.startsWith("delivered") || mode == "expect-final") { 1 } else { 2 }))
        } else {
            let refused = try { let _ = attempt(); false } catch (error: NetworkIOException) {
                if (let NetworkErrorCode.ConnectRefused <- error.code) { error.nativeStatus == 111 } else { false }
            }
            requireFixture("retry changed the terminal refusal or exceeded policy", refused && resolver.attempts ==
                (if (mode == "exhausted") { 3 } else { 1 }))
        }
    } finally { client.close() }
}

private func verifyRetryResponse(response: Http1Response, mode: String, options: IOOptions): Unit {
    let expected: UInt16 = if (mode == "expect-final") { 417 } else { 200 }
    requireFixture("server did not publish final headers", response.head.status == expected)
    if (mode == "delivered") {
        let truncated = try { let _ = readAll(response.body, options); false } catch (_: Http1TruncatedMessage) { true }
        requireFixture("a handed-off response did not retain its own truncation", truncated)
    } else if (mode == "delivered-reset") {
        println("HEAD DELIVERED")
        getStdOut().flush()
        let reset = try { let _ = readAll(response.body, options); false } catch (error: IOException) {
            error.nativeStatus == 104 && error.failureReason == Some(IOFailureReason.SocketReset)
        }
        requireFixture("response reader did not observe the classified post-handoff reset", reset)
    } else if (mode == "expect-final") {
        requireFixture("final Expect refusal carried unexpected data", readAll(response.body, options).isEmpty())
    } else {
        requireFixture("wrong replay response body", String.fromUtf8(readAll(response.body, options)) == "done")
    }
    let _ = response.release(options: options)
}

private class RetryDnsLookup <: Resolver {
    private let inner: DnsClient
    private let deadline: ?MonotonicInstant
    private let endpointPort: UInt16
    var calls = 0

    init(inner: DnsClient, deadline: ?MonotonicInstant, endpointPort: UInt16) {
        this.inner = inner
        this.deadline = deadline
        this.endpointPort = endpointPort
    }

    public prop clock: Clock { get() { inner.clock } }
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        requireFixture("HTTP DNS replay restarted the budget or changed the origin",
            host == "attempt.example.test" && port == endpointPort && options.deadline == deadline)
        calls++
        inner.resolve(host, port, options: options)
    }
}

private func runDnsRetry(net: LinuxNetworkEngine, dnsPort: UInt16, livePort: UInt16, mode: String): Unit {
    let config = DnsClientConfig(nameservers: [IPSocketAddress("127.0.0.1", dnsPort)], attempts: 1,
        maximumMessageBytes: 512)
    let dns = DnsClient(config: config, udp: { address => net.bindDatagram(address) }, tcp: net,
        ids: LinuxDnsTransactionIds(), clock: net.clock)
    try { exerciseDnsPolicy(net, dns, livePort, mode) } finally { dns.close() }
}

private func exerciseDnsPolicy(net: LinuxNetworkEngine, dns: DnsClient, livePort: UInt16, mode: String): Unit {
    let options = boundedOptions(net.clock, budget: 8 * Duration.second)
    let resolver = RetryDnsLookup(dns, options.deadline, livePort)
    let client = HttpClient(HttpRoute(HttpCleartextAssembly(net, resolver: Some(resolver))))
    let request = if (mode == "dns-one-shot") { retryRequest("one-shot") } else { retryRequest("explicit") }
    let policy = if (mode == "dns-disabled") { None<HttpRetryPolicy> } else { retryPolicy("explicit") }
    try {
        let attempt = { => client.request("http://attempt.example.test:${livePort}/retry", request,
            options: options, retry: policy) }
        if (mode == "dns-explicit") {
            verifyRetryResponse(attempt(), mode, options)
            requireFixture("DNS retry count", resolver.calls == 2)
        } else {
            let temporary = try { let _ = attempt(); false } catch (error: DnsError) {
                match (error.reason) {
                    case DnsResolveReason.TemporaryFailure => mode != "dns-nxdomain"
                    case DnsResolveReason.NameNotFound => mode == "dns-nxdomain"
                    case _ => false
                }
            }
            requireFixture("DNS classification was lost or an ineligible request retried", temporary && resolver.calls == 1)
        }
    } finally { client.close() }
}

func qualifyHttpRetry(dead: String, live: String, mode: String): Int64 {
    let streams = LinuxStreamEngine()
    try {
        let net = LinuxNetworkEngine(streams: streams)
        try {
            let first = UInt16.parse(dead)
            let port = UInt16.parse(live)
            if (mode.startsWith("dns-")) { runDnsRetry(net, first, port, mode) }
            else { runRetryPeer(net, first, port, mode) }
        } finally { net.shutdown() }
    } finally { streams.shutdown() }
    println("PASS http1-retry-${mode}")
    0
}
